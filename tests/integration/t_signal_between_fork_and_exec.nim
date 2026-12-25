## A stop signal that reaches the command between fork and exec ends it.
##
## THE DEFECT. `runquota run` forwards SIGTERM and SIGHUP to its child from the
## moment the launch returns, and a terminal's SIGINT reaches the child with the
## rest of the group. Until its exec the child still ran the launcher's own
## handlers: one of them caught the signal in the child, which has nothing to
## forward to, and the exec dropped it. The command ran to its end although
## the launcher had been told to stop.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * SIGTERM and SIGHUP sent to `run`, and SIGINT sent to its child, exactly in
##   the window end the command before it starts, without a cgroup of its own
##   (`fork`) and with one (`clone3`, Linux). Mutations: not blocking the
##   signals before the child is created; not giving them their default in the
##   child; unblocking them in the child before that.
## * A SIGHUP `run` was started with ignored (`nohup`) stays ignored for the
##   command. Mutation: `run` installing its handler over the ignore.
## * Once the command runs, `run` takes and forwards signals again. Mutation:
##   the launcher leaving them blocked.
## * WITHOUT A DAEMON `run` does the same, through the same launch: a signal
##   once the command runs is forwarded and the command's end reported, and
##   one in the window ends the command before it starts. Mutations: no
##   handlers on that path (the signal then ended `run` at once and left its
##   command running); no `childStarted` there (a kept signal never sent).
##
## THE ONE STAND-IN, and why: the window is a fraction of a millisecond. This
## binary is compiled (`t_signal_between_fork_and_exec.nims`) so that a child
## waits there for a file. The binary is the CLI too: started with
## `RUNQUOTA_TEST_AS_CLI` it runs the real `runquota` entry point. The daemon,
## the processes, the signals and the cgroups are real. The design is the
## `acquire` work's (the same seam), for `run`.

import ../support/reasoned_skip

when defined(posix):
  import std/[monotimes, os, osproc, posix, streams, strtabs, strutils, times,
    unittest]

  import runquota_cli_support
  import runquota_cli_support/run_command
  import runquota_process
  import daemon_binary
  import private_daemon_fixture
  when defined(linux):
    import cgroup_test_root

  const AsCli = "RUNQUOTA_TEST_AS_CLI"

  if getEnv(AsCli).len > 0:
    delEnv(AsCli)
    exitWithStatus runThinApp("runquota")

  type
    Target = enum toLauncher, toChild
    Outcome = object
      held, ended: bool
      sent: bool ## the signal was sent to its target
      code: int
      ran: bool  ## the command got as far as its last step
      leases, output: string

  proc awaitFile(path: string): bool =
    let deadline = getMonoTime() + initDuration(seconds = 15)
    while getMonoTime() < deadline:
      if fileExists(path) and readFile(path).len > 0:
        return true
      sleep(5)
    false

  proc signalled(sig: cint; target = toLauncher; inWindow = true;
                 ignored = false; cgroupRoot = ""; daemon = true): Outcome =
    ## Starts `runquota run` on a command that runs 4 s and then leaves a mark,
    ## sends `sig` between the child's fork and its exec (or once the command
    ## runs), to `run` or to the held child, and reports how it ended.
    let root = scratchDir("rqsigexec")
    let socket = root / "d.sock"
    let env = privateEnv(socket)
    for key in ["RUNQUOTA_JOBSERVER_FIFO", "RUNQUOTA_BRIDGE_LEASE",
        "RUNQUOTA_PARENT_LEASE", "RUNQUOTA_PARENT_CPU_MILLI",
        "RUNQUOTA_PARENT_MEMORY_BYTES", "RUNQUOTA_STRICT", "MAKEFLAGS",
        "MFLAGS", "CARGO_MAKEFLAGS"]:
      env.del(key)
    # Without a daemon nothing listens at `socket`: `run` runs unleased.
    let owned = (if daemon: launchOwned(root, socket, env,
      daemonArgs(root, socket, ["--cpu-milli", "1000"])) else: nil)
    defer:
      if owned != nil:
        stopOwned(owned)
      removeDir(root)
    let launcherEnv = newStringTable(modeCaseSensitive)
    for key, value in env:
      launcherEnv[key] = value
    launcherEnv[AsCli] = "1"
    launcherEnv["RUNQUOTA_TEST_HOLD_DIR"] = root
    when defined(linux):
      if cgroupRoot.len > 0:
        launcherEnv[CgroupRootEnvVar] = cgroupRoot
    if not inWindow:
      writeFile(root / "go", "")
    let args = @["run", "--width", "1", "--adapter", "none", "--",
      "/bin/sh", "-c",
      # Under an ignored signal the command sends it to itself first: it must
        # have inherited it ignored to live on.
      (if ignored: "kill -" & $sig & " $$; " else: "") &
      "echo > \"$1/ready\"; i=0; while [ $i -lt 40 ]; do sleep 0.1; " &
      "i=$((i+1)); done; echo > \"$1/ran\"", "sh", root]
    # What the launcher inherits, whatever started this test.
    for s in [SIGTERM, SIGHUP, SIGINT]:
      signal(s, SIG_DFL)
    if ignored:
      signal(sig, SIG_IGN)
    let launcher = startProcess(getAppFilename(), env = launcherEnv,
      args = args, options = {poStdErrToStdOut})
    signal(sig, SIG_DFL)
    defer: launcher.close()
    result.held = awaitFile(root / (if inWindow: "held" else: "ready"))
    # NO `check` IN THIS PROC (a failed one would not fail the case): what
    # happened is returned, and the cases check it.
    if not ignored:
      case target
      of toLauncher:
        result.sent = posix.kill(Pid(launcher.processID), sig) == 0
      of toChild:
        var child = 0
        try:
          child = parseInt(readFile(root / "held").strip())
        except CatchableError:
          discard
        result.sent = child > 0 and posix.kill(Pid(child), sig) == 0
    if inWindow:
      # Long enough for the launcher to have forwarded what it got.
      sleep(300)
      writeFile(root / "go", "")
    result.code = launcher.waitForExit(20_000)
    result.output = launcher.outputStream.readAll()
    if not result.ran:
      # A command left running would write its mark after `run` ended.
      sleep(5000)
    result.ran = fileExists(root / "ran")
    result.leases = (if daemon: cli(env, ["leases", "--json"]).output.strip()
      else: "{\"leases\":[]}")

  template stopped(outcome: Outcome; sig: cint) =
    ## A TEMPLATE, so that each `check` fails the test it is in (in a proc
    ## a failed `check` prints and the case still reports OK); `outcome` is
    ## evaluated once, so the scenario runs once.
    let o = outcome
    checkpoint $o
    check o.held
    check o.sent
    check not o.ran
    check o.code == 128 + sig
    check o.leases == "{\"leases\":[]}"

  suite "a stop signal between fork and exec":
    test "run, SIGTERM to run in the window: the command never runs":
      stopped(signalled(SIGTERM), SIGTERM)

    test "run, SIGHUP to run in the window: the command never runs":
      stopped(signalled(SIGHUP), SIGHUP)

    test "run, SIGINT to the child in the window (a terminal's ^C): the command never runs":
      stopped(signalled(SIGINT, target = toChild), SIGINT)

    test "run, SIGTERM in the window, in a cgroup of its own: the command never runs":
      when defined(linux):
        var reason = ""
        let root = delegatedMemoryTestRoot(reason)
        if root.len == 0:
          skipBecause(reason)
        else:
          stopped(signalled(SIGTERM, cgroupRoot = root), SIGTERM)
          check removeTestRoot(root) == ""
      else:
        skipBecause("cgroups are Linux's: the fork path is the case above")

    test "run started with SIGHUP ignored (nohup): the command keeps it ignored":
      let o = signalled(SIGHUP, ignored = true)
      checkpoint $o
      check o.held
      check o.ran
      check o.code == 0

    test "run, SIGTERM once the command runs: run still forwards it":
      stopped(signalled(SIGTERM, inWindow = false), SIGTERM)
    test "run without a daemon, SIGTERM once the command runs: forwarded, the command ends":
      stopped(signalled(SIGTERM, inWindow = false, daemon = false), SIGTERM)

    test "run without a daemon, SIGHUP to run in the window: the command never runs":
      stopped(signalled(SIGHUP, daemon = false), SIGHUP)
else:
  platformUnavailable("t_signal_between_fork_and_exec", "POSIX",
    "fork and exec are POSIX's")
