## `runquota jobserver --expect-mem SIZE`: the caller's statement of the
## run's peak wins over the key's learned memory figure, as `run`'s does.
##
## WHY. `jobserver --mem` is a reservation, and the learned figure may raise
## it. After two memory kills that figure is doubled, so a bridge that asked
## for less memory at a narrower width was still booked at twice the killed
## run's peak, and its caller had no way to say what this run needs: unlike
## `run`, `jobserver` took no expected peak.
##
## THE CASES, with one key taught a learned figure by three jobserver runs
## that each hold about 300 MB:
##
## 1. `--mem 128M` alone is raised to the learned figure (the reservation
##    rule, unchanged);
## 2. `--mem 128M --expect-mem 128M` is admitted at 128 MiB: the statement
##    decides, the lease records it (`expected_memory_bytes`). Mutation: not
##    attaching the expected peak to the host request books the learned
##    figure again;
## 3. `--expect-mem` under a parent lease is not sent, and says so.
##
## No mocks: the shipped `runquota` and `runquotad` on a private socket,
## real `/bin/sh` children.

when defined(posix):
  import std/[json, os, osproc, strtabs, strutils, unittest]

  import daemon_binary
  import private_daemon_fixture

  const
    MiB = 1024'i64 * 1024'i64
    Key = "test/jobserver-expect-mem"
    Holds300MB = "head -c 300000000 /dev/zero | tail -n 1 > /dev/null"

  proc leaseOf(output, statsKey: string): JsonNode =
    ## The entry of `runquota leases --json` (printed by the command inside
    ## the bridge) whose stats key is `statsKey`, or nil.
    for line in output.splitLines():
      if not line.startsWith("{\"leases\""): continue
      for lease in parseJson(line)["leases"]:
        if lease["command_stats_id"].getStr() == statsKey:
          return lease
    nil

  proc learnedMemoryOf(env: StringTableRef; statsKey: string): BiggestInt =
    ## The learned admission figure of `statsKey`, or -1 without a row.
    result = -1
    let text = cli(env, ["estimates", "--json"]).output
    for row in parseJson(text.strip())["estimates"]:
      if row["command_stats_id"].getStr() == statsKey:
        return row["conservative_memory_bytes"].getBiggestInt()

  let root = scratchDir("rqjsexpect")
  let socket = root / "d.sock"
  let env = privateEnv(socket)
  let daemon = launchOwned(root, socket, env,
    daemonArgs(root, socket, ["--cpu-milli", "4000",
      "--memory-bytes", $(8192'i64 * MiB)]))
  let rq = quoteShell(cliPath())

  suite "jobserver --expect-mem":
    test "the stated peak wins over the learned figure; --mem alone does not":
      for _ in 1 .. 3:
        let teach = cli(env, ["jobserver", "--width", "1", "--mem", "128M",
          "--stats-key", Key, "--", "sh", "-c", Holds300MB])
        checkpoint teach.output
        check teach.code == 0
      let learned = learnedMemoryOf(env, Key)
      checkpoint "learned conservative_memory_bytes: " & $learned
      check learned > 128'i64 * MiB
      # 1. A reservation alone: raised to the learned figure.
      let reserved = cli(env, ["jobserver", "--width", "1", "--mem", "128M",
        "--stats-key", Key, "--", "sh", "-c", rq & " leases --json"])
      checkpoint reserved.output
      check reserved.code == 0
      let raised = leaseOf(reserved.output, Key)
      check not raised.isNil
      if not raised.isNil:
        check raised["resources"]["memory_bytes"].getBiggestInt() == learned
      # 2. The statement decides.
      let stated = cli(env, ["jobserver", "--width", "1", "--mem", "128M",
        "--expect-mem", "128M", "--stats-key", Key, "--",
        "sh", "-c", rq & " leases --json"])
      checkpoint stated.output
      check stated.code == 0
      let lease = leaseOf(stated.output, Key)
      check not lease.isNil
      if not lease.isNil:
        check lease["resources"]["memory_bytes"].getBiggestInt() ==
          128'i64 * MiB
        check lease["expected_memory_bytes"].getBiggestInt() == 128'i64 * MiB

    test "under a parent lease the expected peak is not sent, and it says so":
      let nested = cli(env, ["run", "--width", "2", "--mem", "512M", "--",
        rq, "jobserver", "--width", "1", "--expect-mem", "256M", "--",
        "true"])
      checkpoint nested.output
      check nested.code == 0
      check "--expect-mem not sent: the lease is a sub-lease of parent " &
        "lease" in nested.output

  stopOwned(daemon)
  removeDir(root)
