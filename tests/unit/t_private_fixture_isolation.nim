## The private-daemon fixture gives its daemon and clients an environment
## that answers only to the test: an inherited `RUNQUOTA_PARENT_LEASE` (set
## for everything inside a leased step, such as a suite started by
## `runquota run`) is removed, so a launcher the test starts does not
## believe it runs inside another daemon's lease and skip placement. An
## inherited `RUNQUOTA_STRICT` (agent sessions export it) is removed too, so
## a client the test starts with no daemon warns and runs the command, the
## specified default, instead of refusing.
##
## Mutation: dropping `RUNQUOTA_PARENT_LEASE` from `IsolationKeys` (the key
## then reaches `privateEnv`, and `t_predictive_admission`'s placement case
## fails inside a leased step, as it did under the host's step admission).
## Dropping `RUNQUOTA_STRICT` fails the second case here, and, in a session
## that sets it, `t_run_command`'s and `t_jobserver_command`'s no-daemon
## cases, whose clients then refuse.
##
## No mocks: the fixture's own procs over this process's real environment.

import reasoned_skip

when defined(posix):
  import std/[os, strtabs]

  import private_daemon_fixture

  suite "the private-daemon fixture's isolation":
    test "an inherited parent lease does not reach the test's clients":
      let had = existsEnv("RUNQUOTA_PARENT_LEASE")
      let previous = getEnv("RUNQUOTA_PARENT_LEASE")
      putEnv("RUNQUOTA_PARENT_LEASE", "4242")
      defer:
        if had: putEnv("RUNQUOTA_PARENT_LEASE", previous)
        else: delEnv("RUNQUOTA_PARENT_LEASE")
      check "RUNQUOTA_PARENT_LEASE" in IsolationKeys
      check not cleanEnvironment().hasKey("RUNQUOTA_PARENT_LEASE")
      let env = privateEnv("/nonexistent/rq.sock")
      check not env.hasKey("RUNQUOTA_PARENT_LEASE")
      check env["RUNQUOTA_SOCKET"] == "/nonexistent/rq.sock"

    test "an inherited RUNQUOTA_STRICT does not reach the test's clients":
      let had = existsEnv("RUNQUOTA_STRICT")
      let previous = getEnv("RUNQUOTA_STRICT")
      putEnv("RUNQUOTA_STRICT", "1")
      defer:
        if had: putEnv("RUNQUOTA_STRICT", previous)
        else: delEnv("RUNQUOTA_STRICT")
      check "RUNQUOTA_STRICT" in IsolationKeys
      check not cleanEnvironment().hasKey("RUNQUOTA_STRICT")
      let env = privateEnv("/nonexistent/rq.sock")
      check not env.hasKey("RUNQUOTA_STRICT")
      check env["RUNQUOTA_SOCKET"] == "/nonexistent/rq.sock"
else:
  platformUnavailable("t_private_fixture_isolation", "POSIX",
    "the private-daemon fixture is POSIX-only")
