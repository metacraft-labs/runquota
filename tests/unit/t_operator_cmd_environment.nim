## The environment the Windows ACL fixture gives `cmd.exe` when it runs an
## operator command (`windows_acl_fixture.runCmdLine`), as text, on every
## platform.
##
## That command names `icacls` bare, so `cmd.exe` finds it through `PATH`
## and `PATHEXT`. Started from MSYS bash inside `repro exec`, the inherited
## search list did not find it although the system directory had been put
## in front, so the fixture now builds both values itself. What is asserted:
##
##   * `PATH` is exactly the stock system search list under the system root,
##     whatever the parent spelled (MSYS form `/c/...:/usr/bin`, Windows form,
##     absent, or one too long for `cmd.exe` to read);
##   * `PATHEXT` is `cmd.exe`'s default, never the parent's;
##   * every spelling of either name in the parent is dropped, so the child
##     holds each once (Windows reads names case-insensitively, and two
##     `Path`/`PATH` entries leave which one wins to the reader);
##   * every other variable is passed on unchanged, the empty-named entry
##     Nim reads for a hidden per-drive directory included (the printed
##     command may expand `%USERDOMAIN%\%USERNAME%`);
##   * a system root's trailing separator is neither doubled nor stripped (a
##     drive root `D:\` stays one), and a root that cannot be a directory in
##     a `PATH` list is refused.
##
##   * on Windows only: the real `cmd.exe` that `runCmdLine` starts sees
##     exactly that `PATH` and `PATHEXT`, so the wiring, not only the text,
##     is checked.
##
## No mocks: the function under test is pure, and the Windows case runs the
## real `cmd.exe`.
import std/[strutils, unittest]
import windows_acl_fixture
when defined(windows):
  import std/os

const root = r"C:\Windows"
const systemPath = r"C:\Windows\System32;C:\Windows;C:\Windows\System32\Wbem"

proc lookup(env: seq[(string, string)]; name: string): seq[string] =
  ## Every value whose key is ``name``, compared as Windows does.
  for (key, value) in env:
    if cmpIgnoreCase(key, name) == 0:
      result.add(value)

suite "the operator's cmd.exe searches the system directories, not the parent's PATH":
  test "an MSYS-form parent PATH is replaced, not extended":
    let env = operatorCmdEnvironment(
      [("PATH", "/c/WINDOWS/system32:/usr/bin:/mingw64/bin"),
       ("PATHEXT", ".COM;.EXE;.BAT;.CMD;.VBS;.JS;.PY;.PYW"),
       ("USERNAME", "op"), ("USERDOMAIN", "HOST")], root)
    check env.lookup("PATH") == @[systemPath]
    check env.lookup("PATHEXT") == @[operatorPathExt]
    check env.lookup("USERNAME") == @["op"]
    check env.lookup("USERDOMAIN") == @["HOST"]

  test "every spelling of PATH and PATHEXT is dropped; each is written once":
    let env = operatorCmdEnvironment(
      [("Path", r"C:\tools"), ("PATH", "/usr/bin"), ("path", ""),
       ("PathExt", ".X"), ("PATHEXT", ".Y")], root)
    check env.lookup("PATH") == @[systemPath]
    check env.lookup("PATHEXT") == @[operatorPathExt]
    check env.len == 2

  test "a parent with no PATH, or one too long to read, gives the same list":
    check operatorCmdEnvironment([], root).lookup("PATH") == @[systemPath]
    let long = operatorCmdEnvironment([("Path", 'x'.repeat(40_000))], root)
    check long.lookup("PATH") == @[systemPath]

  test "other variables pass through unchanged and in order":
    # Nim's `envPairs` splits at the first `=`, so Windows' hidden
    # per-drive entry `=C:=C:\work` arrives with an EMPTY name.
    let parent = @[("SystemRoot", root), ("TEMP", r"C:\Users\op\Temp"),
      ("", r"C:=C:\work"), ("RUNQUOTA_X", "a;b")]
    let env = operatorCmdEnvironment(parent, root)
    check env[0 ..< parent.len] == parent

  test "a trailing separator is neither doubled nor stripped":
    check operatorCmdEnvironment([], r"C:\Windows\").lookup("PATH") ==
      @[r"C:\Windows\System32;C:\Windows\;C:\Windows\System32\Wbem"]
    check operatorCmdEnvironment([], r"D:\").lookup("PATH") ==
      @[r"D:\System32;D:\;D:\System32\Wbem"]

  test "a system root that cannot be a PATH entry is refused":
    for bad in ["", "C:\\Win;dows", "C:\\\"Windows\""]:
      expect AssertionDefect:
        discard operatorCmdEnvironment([], bad)

  when defined(windows):
    test "runCmdLine's cmd.exe searches exactly the system directories":
      # The wiring: `runCmdLine` must hand `cmd.exe` this environment, not
      # the launching shell's PATH with the system directory put in front.
      let root = getEnv("SystemRoot", r"C:\Windows")
      let want = operatorCmdEnvironment([], root)
      let (pathCode, pathOut) = runCmdLine("echo %PATH%")
      check pathCode == 0
      check pathOut.strip() == want.lookup("PATH")[0]
      let (extCode, extOut) = runCmdLine("echo %PATHEXT%")
      check extCode == 0
      check extOut.strip() == operatorPathExt
