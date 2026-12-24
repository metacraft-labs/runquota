## `runquota run` on a command that only waited: nothing is learned from it,
## one line says so and names the remedy, and no advice is given on the
## strength of such runs.
##
## `sleep` stands for the waiting client (`systemd-run --wait`, the client of a
## build daemon): what the launcher sees of either is a small process that uses
## no CPU, and `sleep` needs no service manager. The bounds are
## `t_only_waited`'s.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * a key taught 3 GiB keeps that figure through waiting runs. Mutation:
##   sending the figures all the same;
## * a key whose recorded peaks came from waiting runs (an older version
##   learned them) is not told that its declaration is too large. Mutation:
##   the over-declared line printed whatever the run was.
##
## NO MOCKS: the real CLI and a daemon of the test's own.

when defined(posix):
  import std/[osproc, streams, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_core/memory_cap
  import runquota_protocol
  import daemon_binary
  import rqm_daemon

  const RunScope = "session:runquota run"

  suite "a command that only waited":
    test "it teaches nothing, says so, and no declaration is called too large":
      let daemon = startRqmDaemon("rqwaited")
      defer: daemon.stop()
      var client = connectDefault()
      defer: client.close()
      var session = client.registerSession("runquota run", "0")
      defer: session.closeSession()
      for (key, peak) in {"ow-good": 3'u64 * GiB, "ow-poisoned": 6'u64 shl 20}:
        for _ in 1 .. 3:
          var lease = session.requestLease(request(key, 1'u64 * GiB))
          lease.finishWith(succeeded(), peakBytes = peak,
            capBlock = measured(lease.memoryCap.capBytes, peak,
              lease.memoryCap.basis))
      # Side by side, since each has to wait past `MinWaitMillis`.
      const Sleep = @["--", "sleep", "10.5"]
      var runs: seq[Process]
      defer:
        for run in runs: run.close()
      for (key, options) in {"ow-good": newSeq[string](),
          "ow-good": newSeq[string](), "ow-new": newSeq[string](),
          "ow-poisoned": @["--expect-mem", "4G"]}:
        runs.add startProcess(cliPath(), env = privateEnv(daemon.socket),
          args = @["run", "--stats-key", key] & options & Sleep,
          options = {poStdErrToStdOut})
      for run in runs:
        let output = run.outputStream.readAll()
        checkpoint output
        check run.waitForExit() == 0
        check "this command only waited" in output
        check "with 'runquota run' and the same stats key" in output
        check "over-declared" notin output
      let good = client.learnedRow("ow-good", scope = RunScope)
      check good.figure("corroborated_peak_bytes") == 3'u64 * GiB
      check good.figure("sample_count") == 3'u64
      check client.learnedRow("ow-new", scope = RunScope).isNil
      # Its finishes are recorded as they were: only a real run changes them.
      check client.learnedRow("ow-poisoned", scope = RunScope)
        .figure("sample_count") == 3'u64
else:
  import std/unittest

  suite "a command that only waited":
    test "POSIX only: the command is `sleep`":
      skip()
