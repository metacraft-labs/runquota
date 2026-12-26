## A launcher that cannot write its own notices still runs the command.
##
## `runquota run`, `acquire`, `jobserver` and `endpoint attest` say things of
## their own on standard error. When standard error is closed, or a pipe whose
## reader has exited, those writes fail; the command must run all the same,
## and the launcher must exit with the command's status (7 here).
##
## Every launcher is started in both conditions, without a daemon and with
## one (`run` also inside a bridge). Each start is one that says something
## BEFORE the command starts. That is not assumed: the control starts the
## same line with standard error in a file, and the command itself records
## that the file already holds the notice named in `says`.
##
## A closed standard error must also reach the command closed, and must not
## be a number the launcher's own files or sockets then take: with a daemon,
## a notice would otherwise be written into the connection.
##
## No mocks: the real launchers, a real `runquotad` on a private endpoint,
## a real shell's closed descriptors and broken pipes.

import ../support/reasoned_skip

when defined(posix):
  import std/[os, osproc, strtabs, strutils, unittest]

  import ../support/private_daemon_fixture
  import daemon_binary

  type Launch = object
    name: string
    args: string ## the launcher and its options, up to the command
    says: string ## words of a notice it gives before the command starts
    env: seq[(string, string)]

  const
    MinorKnob = ("RUNQUOTA_TEST_DAEMON_MINOR", "not-a-minor")
      ## A notice at every connection of a test build's client.
    Standalone = ("RUNQUOTA_REPORT_STANDALONE", "1")
    WithoutDaemon = [
      Launch(name: "run", args: "run --verbose --width 1 --adapter none",
        says: "runquota run: no daemon reached"),
      Launch(name: "acquire", args: "acquire", env: @[Standalone],
        says: "runquota acquire: no daemon reached"),
      Launch(name: "jobserver", args: "jobserver --verbose",
        says: "runquota jobserver: "),
      Launch(name: "endpoint attest", args: "endpoint attest",
        says: "runquota endpoint attest: not attesting ")]
    WithDaemon = [
      Launch(name: "run", args: "run --verbose --width 1 --adapter none",
        says: "runquota run: lease "),
      Launch(name: "acquire", args: "acquire", env: @[MinorKnob],
        says: "runquota: test knob "),
      Launch(name: "jobserver", args: "jobserver --verbose --width 2",
        says: "runquota jobserver: ")]

  proc sh(root, script: string; env: StringTableRef): int =
    ## `script` in `/bin/sh`, with a deadline: a launcher that hangs is ended
    ## and gives 137 rather than holding up the suite.
    var process = startProcess("/bin/sh", workingDir = root, env = env,
      args = ["-c", script], options = {})
    defer: process.close()
    process.waitForExit(60_000)

  proc envFor(base: StringTableRef; launch: Launch): StringTableRef =
    result = newStringTable(modeCaseSensitive)
    for key, value in base: result[key] = value
    result["RUNQUOTA_CLI"] = cliPath()
    result["SAYS"] = launch.says
    for (key, value) in launch.env: result[key] = value

  proc readOr(path, other: string): string =
    if fileExists(path): readFile(path).strip() else: other

  template checkLaunches(root: string; base: StringTableRef;
                         launches: openArray[Launch]; where: string) =
    for launch in launches:
      # The command says that it ran, and whether the launcher had already
      # said something when it started.
      let command = "\"$RUNQUOTA_CLI\" " & launch.args &
        " -- /bin/sh -c 'if grep -qF \"$SAYS\" err 2>/dev/null; then " &
        "echo yes; else echo no; fi > ran; exit 7'"
      let env = envFor(base, launch)
      # In the last one the subshell writes until a write fails, so the
      # reader is known to be gone before the launcher starts.
      let conditions = [
        ("standard error in a file (control)",
          command & " >out 2>err; echo $? > status"),
        ("standard error closed",
          command & " >out 2>&-; echo $? > status"),
        ("standard error a pipe nobody reads",
          "{ (trap '' PIPE; while echo x; do sleep 0.05; done) >&2; " &
          command & "; echo $? > status; } 2>&1 >out | true")]
      for (condition, script) in conditions:
        checkpoint launch.name & " " & where & ", " & condition
        for name in ["ran", "err", "out", "status"]:
          removeFile(root / name)
        check sh(root, script, env) == 0
        let isControl = "control" in condition
        checkpoint "standard error: " & readOr(root / "err", "none")
        check readOr(root / "ran", "the command did not run") ==
          (if isControl: "yes" else: "no")
        check readOr(root / "status", "none") == "7"

  suite "a launcher's notices never end the command":
    test "without a daemon the command runs and its status is returned":
      let root = scratchDir("rqnot")
      defer: removeDir(root)
      checkLaunches(root, privateEnv(root / "nobody.sock"), WithoutDaemon,
        "without a daemon")

    test "under a daemon's lease the command runs and its status is returned":
      let root = scratchDir("rqnot")
      defer: removeDir(root)
      let socket = root / "d.sock"
      let env = privateEnv(socket)
      let daemon = launch(root, socket, env)
      defer: stopOwned(daemon)
      prerequisite awaitSocket(daemon, socket), "no daemon"
      checkLaunches(root, env, WithDaemon, "with a daemon")

    test "a run inside a bridge says it joined and runs its command":
      let root = scratchDir("rqnot")
      defer: removeDir(root)
      let socket = root / "d.sock"
      let env = privateEnv(socket)
      let daemon = launch(root, socket, env)
      defer: stopOwned(daemon)
      prerequisite awaitSocket(daemon, socket), "no daemon"
      checkLaunches(root, env, [Launch(name: "run in a bridge",
        args: "jobserver --width 2 -- \"$RUNQUOTA_CLI\" run --verbose " &
          "--width 1 --adapter none",
        says: "runquota run: joined the jobserver")], "with a daemon")

    test "a closed standard error reaches the command closed":
      let root = scratchDir("rqnot")
      defer: removeDir(root)
      let env = envFor(privateEnv(root / "nobody.sock"), Launch())
      # dup2 of a closed descriptor fails, and only then: `/dev/null` in its
      # place would let the redirection through.
      const probe = "/bin/sh -c 'if (exec 9>&2); then " &
        "echo open; else echo closed; fi > seen'"
      for launcher in ["", "\"$RUNQUOTA_CLI\" run --width 1 --adapter none -- ",
                       "\"$RUNQUOTA_CLI\" jobserver -- "]:
        for (close, expected) in [(" 2>&-", "closed"), (" 2>err", "open")]:
          checkpoint "launcher: " & launcher & close
          removeFile(root / "seen")
          check sh(root, launcher & probe & close, env) == 0
          check readOr(root / "seen", "none") == expected
else:
  platformUnavailable("t_launcher_notices_never_end_the_command", "POSIX",
    "closed descriptors and broken pipes are set up by a POSIX shell")
