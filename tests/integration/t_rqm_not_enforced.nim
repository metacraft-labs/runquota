## A memory cap that applies but that the platform layer did not enforce is
## SAID by every CLI launcher, never silent.
##
## Where a platform cannot put the cap in place (Linux needs a cgroup root,
## which the suite leaves off), a launch asked
## to apply a cap runs uncapped. macOS arms its own tracker for every capped
## launch, so there the cap IS applied and nothing is said. That must be visible: `runquota run`,
## `acquire -- CMD` and `jobserver` print `memory cap not enforced: <why>` on
## stderr as the command starts, as an unenforceable `--cap` does, and the
## command still runs. `RUNQUOTA_MEMORY_CAP=1G` makes a cap apply with no
## host file, and `RUNQUOTA_MEMORY_CAP=kill` applies the grant's own cap;
## with `RUNQUOTA_MEMORY_CAP=none` nothing applies and nothing is
## said. With `RUNQUOTA_MEMORY_CAP=advisory` the grant's cap applies in
## advisory mode, which asks for no enforcement, so an unplaced tree is not
## reported as "not enforced" either. With the variable unset and no host file, the platform default
## applies, narrowed for the launch: on macOS a cap applies (advisory for
## the derived command id these launches have), and on Linux, where
## placement is off, the default is off and nothing is said -- a default the
## user never chose must not print "not enforced" on every launch.
##
## Where placement is on (a test root of its own, Linux), the default
## follows the command id: `runquota run` without `--stats-key` applies the
## cap in advisory mode (its derived id `run/<program>@<project>` is shared
## by unrelated commands), and with `--stats-key` in kill mode, the
## enclosing unit being safe on a host where this arm runs.
##
## Falsifying mutations: `memoryCapNotEnforced` answering "" -- every
## launcher then runs the uncapped tree with nothing said; the note not
## checking the mode -- the advisory row then says "not enforced"; the Linux default
## not following placement -- the silent arm then says "not enforced"; the
## derived-key rule dropped -- the derived arm is then kill.
##
## No mocks: the built `runquotad` and `runquota`, real commands.

when defined(posix):
  import std/[os, strtabs, strutils, unittest]

  import rqm_daemon
  import runquota_daemon/host_config
  when defined(linux):
    import cgroup_test_root
    import runquota_process/memory_cap_unit

  proc withCap(daemon: RqmDaemon; value: string): StringTableRef =
    result = privateEnv(daemon.socket)
    if value.len > 0:
      result["RUNQUOTA_MEMORY_CAP"] = value
    else:
      result.del("RUNQUOTA_MEMORY_CAP")
    # The suite's default, stated: no cgroup root, so Linux cannot place the
    # cap either.
    result["RUNQUOTA_CGROUP_ROOT"] = "off"

  suite "a cap that is not enforced is said":
    test "run, acquire and jobserver say so, and the command still runs":
      let daemon = startRqmDaemon("rqmnote")
      defer: daemon.stop()
      for (verb, args) in [
          ("run", @["run", "--", "/bin/sh", "-c", "echo ran"]),
          ("acquire", @["acquire", "--cpu", "1000", "--mem", "64MiB", "--",
            "/bin/sh", "-c", "echo ran"]),
          ("jobserver", @["jobserver", "--", "/bin/sh", "-c", "echo ran"])]:
        checkpoint(verb)
        let capped = cli(daemon.withCap("1G"), args)
        checkpoint(capped.output)
        check capped.code == 0
        check "ran" in capped.output
        when defined(macosx):
          check "memory cap not" notin capped.output
        else:
          check "runquota " & verb & ": memory cap not enforced: " in
            capped.output
        # The grant's own cap in kill mode, the caller's choice: not
        # enforced, so said. The control for the advisory row below: the
        # same grant carries a cap, so the advisory silence is not a grant
        # with nothing in it.
        let killed = cli(daemon.withCap("kill"), args)
        checkpoint(killed.output)
        check killed.code == 0
        check "ran" in killed.output
        when defined(macosx):
          check "memory cap not" notin killed.output
        else:
          check "runquota " & verb & ": memory cap not enforced: " in
            killed.output
        # The same cap in advisory mode, the caller's choice: advisory asks
        # for no enforcement, so a launcher that cannot place the tree has
        # nothing to report. Before, every leased step of a caller that
        # chose advisory on a host without a cgroup root printed the note.
        let advisory = cli(daemon.withCap("advisory"), args)
        checkpoint(advisory.output)
        check advisory.code == 0
        check "ran" in advisory.output
        check "memory cap not" notin advisory.output
        # The cap ruled out for the run: nothing to enforce, nothing said.
        let uncapped = cli(daemon.withCap("none"), args)
        checkpoint(uncapped.output)
        check uncapped.code == 0
        check "memory cap not" notin uncapped.output
        # The variable unset and no host file: the platform default,
        # narrowed. Linux has no root here, so the default is off and
        # nothing is said; macOS applies its own tracker, which needs none.
        # Only where the host file leaves the mode to the default.
        if not fileExists(hostConfigPath):
          let silent = cli(daemon.withCap(""), args)
          checkpoint(silent.output)
          check silent.code == 0
          check "memory cap not" notin silent.output

  when defined(linux):
    suite "where placement is on, the default follows the command id":
      test "a derived id is advisory, a given one is kill":
        if fileExists(hostConfigPath):
          echo "SKIPPED: " & hostConfigPath & " sets this host's mode"
          skip()
        else:
          var rootReason = ""
          let testRoot = delegatedTestRoot(rootReason)
          if testRoot.len == 0:
            echo "SKIPPED: " & rootReason
            skip()
          else:
            defer:
              let left = removeTestRoot(testRoot)
              if left.len > 0: echo "test root left: " & left
            let daemon = startRqmDaemon("rqmdefault")
            defer: daemon.stop()
            var env = daemon.withCap("")
            env["RUNQUOTA_CGROUP_ROOT"] = testRoot
            let derived = cli(env, ["run", "--verbose", "--", "/bin/sh",
              "-c", "echo ran"])
            checkpoint(derived.output)
            check derived.code == 0
            check "ran" in derived.output
            check ", mcaAdvisory)" in derived.output
            check "derived command id" in derived.output
            let given = cli(env, ["run", "--verbose", "--stats-key",
              "rqm-default-given", "--", "/bin/sh", "-c", "echo ran"])
            checkpoint(given.output)
            check given.code == 0
            # Kill where the units above the root are safe, advisory naming
            # why where they are not: asked as a launch asks.
            let unsafe = memoryCapUnitUnsafeAtLaunch(testRoot)
            if unsafe.len == 0:
              check ", mcaKill)" in given.output
            else:
              check ", mcaAdvisory)" in given.output
              check "kill is unsafe" in given.output
            check "memory cap not" notin given.output

when not defined(posix):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_rqm_not_enforced", "POSIX",
    "its fixtures drive a private runquotad over a Unix-domain socket and POSIX process APIs; the Windows named-pipe daemon has its own tests")
