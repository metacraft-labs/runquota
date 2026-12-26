## `runquota run -- systemd-run --user --scope CMD` learns CMD's real peak.
##
## `systemd-run --scope` moves itself into a cgroup of its own and then becomes
## the command, so the cgroup the launcher measures never holds the command's
## memory. The command is still the launcher's child, and its size is learned
## from that (`memory_caps.jobLeftItsCgroup`; the rule's other cases are in
## `t_a_command_that_left_its_cgroup_teaches_its_size`).
##
## WHAT IS GUARDED, with the change that makes it fail: three runs in a scope
## teach a peak of the command's size. Mutation: learning the cgroup's figure
## alone (a few MiB). The same command started directly teaches the same, so
## the case measures the scope and not the command.
##
## SKIPPED, with the reason, where this user has no `systemd-run --user` or no
## delegated cgroup v2 subtree for the test root. NO MOCKS: the real CLI, a
## daemon of the test's own, real scopes, and real memory: this program,
## started again with `--alloc`, touches 300 MiB.

when defined(linux):
  import std/[os, osproc, posix, strtabs, strutils, unittest]

  import cgroup_test_root
  import runquota_client
  import rqm_daemon

  const
    MiB = 1'u64 shl 20
    JobMiB = 300

  if paramCount() >= 1 and paramStr(1) == "--alloc":
    var bytes = newSeqUninit[byte](JobMiB * 1024 * 1024)
    var at = 0
    while at < bytes.len:
      bytes[at] = 1
      at += 4096
    # Held long enough to be there when the tree is read.
    sleep(300)
    quit(if bytes[0] == 1: 0 else: 3)

  proc systemdRunProblem(): string =
    if findExe("systemd-run").len == 0:
      return "no systemd-run on PATH"
    let (output, code) = execCmdEx("systemd-run --user --scope -q -- true")
    if code == 0: ""
    else: "systemd-run --user --scope does not work here (exit " & $code &
      "): " & output.strip()

  suite "a step that moves to a scope of its own":
    test "its own size is learned, as when it is started directly":
      var reason = systemdRunProblem()
      let root = if reason.len == 0: delegatedMemoryTestRoot(reason) else: ""
      if root.len == 0:
        echo "SKIPPED: " & reason
        skip()
      else:
        defer:
          let left = removeTestRoot(root)
          check left == ""
        let daemon = startRqmDaemon("rqscope")
        defer: daemon.stop()
        var env = privateEnv(daemon.socket)
        # The cap's own mechanism measures the run: it is what missed the
        # command, and it is off in the shared environment.
        env.del("RUNQUOTA_MEMORY_CAP")
        env["RUNQUOTA_CGROUP_ROOT"] = root
        let job = @[getAppFilename(), "--alloc"]
        for _ in 1 .. 3:
          for (key, prefix) in {"st-direct": newSeq[string](),
              "st-scope": @["systemd-run", "--user", "--scope", "-q", "--"]}:
            let ran = cli(env, @["run", "--stats-key", key, "--"] & prefix &
              job)
            checkpoint key & ": " & ran.output
            check ran.code == 0
        var client = connectDefault()
        defer: client.close()
        for key in ["st-direct", "st-scope"]:
          let learned = client.learnedRow(key,
            scope = "session:runquota run").figure("corroborated_peak_bytes")
          checkpoint key & " learned " & $(learned div MiB) & " MiB"
          check learned >= uint64(JobMiB) * MiB
          check learned < 2'u64 * uint64(JobMiB) * MiB
else:
  import ../support/reasoned_skip

  suite "a step that moves to a scope of its own":
    test "Linux only: elsewhere no cgroup measures a run":
      skipBecause("Linux only: a systemd scope and a cgroup v2 leaf are " &
        "what this case measures, and " & HostOsName & " has neither")
