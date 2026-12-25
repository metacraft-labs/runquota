## `runquota run --expect-mem D` says, in one line, when the command's corroborated peak P disagrees with D in either
## direction (since 2026-12-10). The thresholds are `declarationMismatch`'s
## (`tests/unit/t_rqm_declaration_mismatch.nim`); this drives the whole path:
## the daemon learns P from finished runs, carries it in the grant to a
## current client, and the real CLI prints the line, and admission is
## unaffected. An under-declaration is said before the command starts, while
## it can still be stopped; an over-declaration when it has ended, once it is
## known that the command was measured at all
## (`t_a_command_that_only_waited_teaches_nothing`).
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## * Under-declared (runs at 4 GiB, D = 1 GiB) and over-declared (runs at
##   1 GiB, D = 8 GiB) each print their line, the first before the command
##   runs and the second after it. Mutations: the launcher not printing it;
##   printing it at the other time.
## * The line names how the run P came from ended, a failed one included.
##   Mutation: the daemon not carrying the row's origin into the grant.
## * A key with two runs (no P) and a key whose runs agree with D print
##   nothing. Mutation: the daemon sending a P from fewer than three runs.
##
## THE RUNS' FIGURES ARE CHOSEN. The finishes that teach P are sent by the
## ordinary client library under the session `runquota run` registers, as
## `tests/support/rqm_daemon.nim` explains; the run that prints is the real
## `runquota` CLI. No mocks.
##
## ON EVERY PLATFORM. The line and the launcher's print of it are the same
## code everywhere; `rqm_daemon` starts the private daemon over a
## Unix-domain socket on POSIX and over a named pipe on Windows. The command
## the CLI runs is the platform's own shell printing one word: `sh -c` on
## POSIX, `cmd.exe /c` (`%ComSpec%`) on Windows.

import std/[strutils, unittest]
when defined(windows):
  import std/os

import runquota_client
import runquota_core
import runquota_protocol
import rqm_daemon

proc teach(session: var RunQuotaSession; key: string; peak: uint64;
           runs: int; finish = succeeded()) =
  for _ in 1 .. runs:
    var lease = session.requestLease(request(key, 1'u64 * GiB))
    lease.finishWith(finish, peakBytes = peak,
      capBlock = measured(lease.memoryCap.capBytes, peak,
        lease.memoryCap.basis))

proc runWith(daemon: RqmDaemon; key, expected: string):
    tuple[code: int; output: string] =
  when defined(windows):
    daemon.rqmCli(["run", "--stats-key", key, "--expect-mem", expected,
      "--", getEnv("ComSpec", "cmd.exe"), "/c", "echo", "COMMAND-RAN"])
  else:
    daemon.rqmCli(["run", "--stats-key", key, "--expect-mem", expected,
      "--", "sh", "-c", "echo COMMAND-RAN"])

suite "a declaration that disagrees with the corroborated peak":
  test "under and over print one line, before and after the command; agreement and no P, none":
    let daemon = startRqmDaemon("rqmmismatch")
    defer: daemon.stop()
    var client = connectDefault()
    defer: client.close()
    # The scope `runquota run` learns in.
    var session = client.registerSession("runquota run", "0")
    session.teach("mm-under", 4'u64 * GiB, 3)
    session.teach("mm-over", 1'u64 * GiB, 3)
    session.teach("mm-fresh", 4'u64 * GiB, 2)
    session.teach("mm-failed", 1'u64 * GiB, 1)
    session.teach("mm-failed", 4'u64 * GiB, 2, failed(3'u32))

    let under = daemon.runWith("mm-under", "1G")
    checkpoint under.output
    check under.code == 0
    check "under-declared" in under.output
    check under.output.find("under-declared") <
      under.output.find("COMMAND-RAN")
    check under.output.count("declared:") == 1
    check "the second-largest of its last 3 runs, from a run that " &
      "succeeded at 20" in under.output

    # The daemon learned this figure from runs that failed, and says so.
    let fromFailed = daemon.runWith("mm-failed", "1G")
    checkpoint fromFailed.output
    check fromFailed.code == 0
    check "under-declared" in fromFailed.output
    check "from a run that failed with exit status 3 at 20" in
      fromFailed.output

    let over = daemon.runWith("mm-over", "8G")
    checkpoint over.output
    check over.code == 0
    check "over-declared" in over.output
    check over.output.find("over-declared") >
      over.output.find("COMMAND-RAN")

    let agreeing = daemon.runWith("mm-over", "1G")
    checkpoint agreeing.output
    check agreeing.code == 0
    check "declared" notin agreeing.output
    check "COMMAND-RAN" in agreeing.output

    let fresh = daemon.runWith("mm-fresh", "1G")
    checkpoint fresh.output
    check fresh.code == 0
    check "declared" notin fresh.output
    check "COMMAND-RAN" in fresh.output
    session.closeSession()
