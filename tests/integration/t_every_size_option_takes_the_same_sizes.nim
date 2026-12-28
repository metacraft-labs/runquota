## `--mem SIZE` means one number of bytes, whichever subcommand reads it.
##
## WHY. `runquota acquire` had a size parser of its own. `acquire --mem 39G`
## died with `invalid unsigned integer: 39g`, exit 1, while `run --mem 39G`
## and `jobserver --mem 39G` worked; and `acquire --mem 64MB` worked while
## `run --mem 64MB` was refused. A script that moved from one subcommand to
## another broke on a size that was fine before.
##
## THE CASES. One table of spellings goes through `run`, `acquire` and
## `jobserver` (`--mem`), and through `run` and `jobserver` `--expect-mem`:
##
## * every good spelling is taken by all of them, and the lease the daemon
##   holds while the command runs (`runquota leases --json`, asked from
##   inside the lease) has exactly the bytes the table names. The bytes are
##   written out, not computed, so a unit that means the wrong thing cannot
##   agree with itself;
## * every bad spelling is refused by all of them with exit 2 before the
##   command runs, with a message that names the option, every accepted form
##   (`ByteSizeForms`) and what was given;
## * `expect-growth --to` and (Linux) `vm hold --memory-bytes` refuse the same bad
##   spellings with the same message.
##
## Mutation check: giving `acquire` a parser of its own again (binary
## `KiB`/`MiB`/`GiB` only, `parseUInt` otherwise) fails both cases.
##
## No mocks: the shipped `runquota` and `runquotad` and a private daemon.

when defined(posix):
  import std/[json, os, osproc, streams, strutils, unittest]

  import daemon_binary
  import nested_clients_fixture
  import runquota_core/byte_sizes

  const
    BoundSeconds = 120
      ## Far above the few seconds the table takes on a loaded host.
    Good = [("67108864", 67108864'i64), ("65536K", 67108864'i64),
      ("65536KiB", 67108864'i64), ("64M", 67108864'i64),
      ("64m", 67108864'i64), ("64MiB", 67108864'i64),
      ("64mib", 67108864'i64), ("1G", 1073741824'i64),
      ("1g", 1073741824'i64), ("1GiB", 1073741824'i64),
      ("1gib", 1073741824'i64), ("64000KB", 64000000'i64),
      ("64MB", 64000000'i64), ("64mb", 64000000'i64),
      ("1GB", 1000000000'i64)]
    Bad = ["", "0", "0G", "G", "-1", "1.5G", "1 G", "1Gi", "lots",
      "99999999999999999999", "20000000T"]
    MemVerbs = [("run", "--mem"), ("acquire", "--mem"),
      ("jobserver", "--mem"), ("run", "--expect-mem"),
      ("jobserver", "--expect-mem")]

  proc runBad(daemon: NestedDaemon; args: openArray[string]):
      tuple[output: string; code: int] =
    ## `runquota ARGS`, stderr merged, for a command line that must be
    ## refused before the daemon is asked for anything.
    let process = startProcess(cliPath(), args = args, env = daemon.env,
      options = {poStdErrToStdOut})
    defer: process.close()
    let output = process.outputStream.readAll()
    (output, process.waitForExit(30_000))

  suite "every size option takes the same sizes":
    test "a good size is the same number of bytes in every subcommand":
      var daemon = startNestedDaemon("rqsizes", 1000)
      defer: daemon.stop()
      # One lease at a time, each asked for from the shell, so every
      # subcommand gets the spelling exactly as a script would pass it.
      var body = ""
      for v, (verb, option) in MemVerbs:
        for s, (spelling, _) in Good:
          let key = "s" & $v & "-" & $s
          body.add("\"$RQN_CLI\" " & verb & " " & option & " " &
            quoteShell(spelling) & " --stats-key " & key &
            " -- sh -c '\"$RQN_CLI\" leases --json > \"$RQN_DIR/" & key &
            ".json\"'\necho \"" & key & "-rc=$?\"\n")
      let script = daemon.writeScript("sizes.sh", body)
      let outcome = daemon.runWith(daemon.env,
        ["run", "--stats-key", "warm-up", "--", "true"], BoundSeconds)
      checkpoint outcome.output
      check outcome.code == 0
      let shell = startProcess("/bin/sh", args = [script], env = daemon.env,
        options = {poStdErrToStdOut})
      defer: shell.close()
      let output = shell.outputStream.readAll()
      check shell.waitForExit(BoundSeconds * 1000) == 0
      var compared = 0
      for v, (verb, option) in MemVerbs:
        for s, (spelling, bytes) in Good:
          let key = "s" & $v & "-" & $s
          checkpoint verb & " " & option & " " & spelling
          if (key & "-rc=0") notin output:
            checkpoint output
          check (key & "-rc=0") in output
          let lease = readJsonFile(daemon.root / (key & ".json")).
            leaseByStatsKey(key)
          check not lease.isNil
          if option == "--expect-mem":
            check (if lease.isNil: -1'i64
              else: lease{"expected_memory_bytes"}.getBiggestInt()) == bytes
          else:
            check lease.memoryOf == bytes
          inc compared
      check compared == MemVerbs.len * Good.len

    test "a bad size is refused everywhere, naming every accepted form":
      var daemon = startNestedDaemon("rqsizeb", 1000)
      defer: daemon.stop()
      for bad in Bad:
        for (verb, option) in MemVerbs:
          let marker = daemon.root / "ran"
          let refused = daemon.runBad([verb, option, bad, "--", "touch",
            marker])
          checkpoint verb & " " & option & " `" & bad & "`: " & refused.output
          check refused.code == 2
          check byteSizeRefusal(option, bad) in refused.output
          check ByteSizeForms in refused.output
          check not fileExists(marker)
        var others = @[@["expect-growth", "some-key", "--to", bad]]
        when defined(linux):
          # Elsewhere `vm hold` refuses every command line alike.
          others.add(@["vm", "hold", "--name", "v", "--cpu-milli", "1000",
            "--pid", "1", "--memory-bytes", bad])
        for args in others:
          let refused = daemon.runBad(args)
          checkpoint args.join(" ") & ": " & refused.output
          check refused.code == 2
          check byteSizeRefusal(args[^2], bad) in refused.output
      # The option given last, with no value at all.
      for (verb, option) in MemVerbs:
        let refused = daemon.runBad([verb, option])
        checkpoint verb & " " & option & ": " & refused.output
        check refused.code == 2
        check ByteSizeForms in refused.output
