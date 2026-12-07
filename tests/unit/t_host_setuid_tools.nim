## Tests find the host's set-user-id id-mapping helpers where the host puts
## them, and hand them to a child that runs them by name.
##
## WHAT IS GUARDED (`tests/support/host_setuid_tools`).
##
## 1. THE RESOLUTION. `resolveSetuidTool` finds a helper on the given `PATH`;
##    when `PATH` has none -- an action's `PATH` under `repro test` holds only
##    the recipe's declared tools -- it falls back to the host's directories
##    in order (NixOS's `/run/wrappers/bin` before `/usr/bin`); it skips a
##    relative `PATH` element and a file without an execute bit; and it
##    answers "" when there is none, for the caller to name. Falsifying
##    mutation: a `PATH`-only lookup (the code this replaced) -- the
##    fallback cases then get "".
## 2. THE CHILD'S PATH. `addToolDirsToPath` puts each found tool's directory
##    at the front of a child's `PATH`, once, in order, and keeps the rest;
##    empty entries change nothing. Falsifying mutation: appending instead
##    of prepending -- a non-set-user-id copy earlier on the child's `PATH`
##    would then win, and the order check fails.
##
## FIXTURE: scratch directories holding files this test writes. NO MOCKS:
## the real resolver over a real filesystem.

when defined(posix):
  import std/[os, strtabs, tempfiles, unittest]

  import host_setuid_tools

  proc writeTool(path: string; executable = true) =
    writeFile(path, "#!/bin/sh\nexit 0\n")
    setFilePermissions(path,
      if executable: {fpUserRead, fpUserWrite, fpUserExec}
      else: {fpUserRead, fpUserWrite})

  suite "host_setuid_tools":
    test "found on PATH first, then in the host's directories in order":
      let root = createTempDir("rq-setuid-", "")
      defer: removeDir(root)
      for dir in ["path", "wrappers", "usr-bin"]: createDir(root / dir)
      let conventional = [root / "wrappers", root / "usr-bin"]
      writeTool(root / "usr-bin" / "newuidmap")
      # Only the last directory has it.
      check resolveSetuidTool("newuidmap", root / "path", conventional) ==
        root / "usr-bin" / "newuidmap"
      # The earlier directory wins over the later one.
      writeTool(root / "wrappers" / "newuidmap")
      check resolveSetuidTool("newuidmap", root / "path", conventional) ==
        root / "wrappers" / "newuidmap"
      # PATH wins over both.
      writeTool(root / "path" / "newuidmap")
      check resolveSetuidTool("newuidmap", root / "path", conventional) ==
        root / "path" / "newuidmap"

    test "a relative PATH element and a non-executable file are skipped":
      let root = createTempDir("rq-setuid-", "")
      defer: removeDir(root)
      createDir(root / "plain")
      createDir(root / "wrappers")
      writeTool(root / "plain" / "newgidmap", executable = false)
      writeTool(root / "wrappers" / "newgidmap")
      check resolveSetuidTool("newgidmap", "relative" & $PathSep &
        root / "plain", [root / "wrappers"]) == root / "wrappers" / "newgidmap"

    test "none anywhere answers empty":
      let root = createTempDir("rq-setuid-", "")
      defer: removeDir(root)
      check resolveSetuidTool("newuidmap", root, [root / "absent"]) == ""

    test "the found tools' directories go first on a child's PATH, once":
      var env = newStringTable(modeCaseSensitive)
      env["PATH"] = "/a" & $PathSep & "/run/wrappers/bin" & $PathSep & "/b"
      addToolDirsToPath(env, ["/run/wrappers/bin/newuidmap", "",
        "/run/wrappers/bin/newgidmap", "/opt/x/newuidmap"])
      check env["PATH"] == "/run/wrappers/bin" & $PathSep & "/opt/x" &
        $PathSep & "/a" & $PathSep & "/b"
      var unchanged = newStringTable(modeCaseSensitive)
      unchanged["PATH"] = "/a"
      addToolDirsToPath(unchanged, ["", ""])
      check unchanged["PATH"] == "/a"
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_host_setuid_tools", "Linux and macOS",
    "it finds the host's set-user-id newuidmap and newgidmap, which user namespaces need; Windows has neither")
