## The daemon's own memory settings take the sizes the CLI takes, and a plain
## number of bytes keeps the meaning it has in the files hosts already have.
##
## WHY. `runquota run --mem 96GiB` worked while `runquotad --memory-bytes
## 96GiB` died with an unhandled ValueError, and `memory_bytes = "96GiB"` in
## the host file was refused. All of them now read `byte_sizes`; the ones that
## took plain numbers before do it through `parseByteCount`, which must not
## change one of those numbers: hosts carry them in their host files and
## service definitions.
##
## THE CASES:
##
## * every plain number the old readers took means what THEIR parser
##   (`parseUInt`) says, 0 and `_` included, and zero of a unit is zero;
## * a daemon started with sizes in its flags reports exactly those bytes
##   (`runquota status`, `runquota topology`), and so does one started
##   with the same amounts as plain numbers, and with 0 as the heavy
##   threshold;
## * a daemon whose host file has quoted sizes, and one whose file has the
##   integers, report the same bytes;
## * a bad size ends the daemon's start with exit 2 and the shared message.
##
## Mutation checks: refusing 0 in `parseByteCount` (calling `parseByteSize`
## directly) fails the first two cases; `parseUInt` back in one flag fails
## the second and the last; `parseInteger` back in the host file fails the
## third; `GiB` read as 1000-based fails the second and third.
##
## No mocks: the shipped `runquota` and `runquotad`, private daemons.

when defined(posix):
  import std/[json, os, osproc, streams, strtabs, strutils, unittest]

  import daemon_binary
  import private_daemon_fixture
  import runquota_core/byte_sizes

  const
    Plain = ["0", "1", "17179869184", "103079215104", "103_079_215_104",
      "1_0", "007", "+5", "18446744073709551615"]
    Bad = ["", "lots", "-1", "1.5GiB", "1Gi", "_1", "0Q", "0x10",
      "18446744073709551616", "20000000T", "1 0"]

  proc cliText(env: StringTableRef; args: openArray[string]): string =
    let process = startProcess(cliPath(), args = args, env = env)
    defer: process.close()
    result = process.outputStream.readAll()
    discard process.waitForExit(30_000)

  proc query(env: StringTableRef; args: openArray[string]): JsonNode =
    ## The JSON answer of `runquota ARGS`; an empty object when there is
    ## none, so a missing figure fails a comparison and not the parser.
    try: parseJson(env.cliText(args))
    except CatchableError: newJObject()

  proc memoryPressure(env: StringTableRef): JsonNode =
    ## What `runquota status` prints as `memory_pressure: {...}`.
    const Label = "memory_pressure: "
    for line in env.cliText(["status"]).splitLines:
      if line.startsWith(Label):
        return try: parseJson(line[Label.len .. ^1])
          except CatchableError: newJObject()
    newJObject()

  proc figure(node: JsonNode; path: varargs[string]): int64 =
    var at = node
    for key in path:
      at = at{key}
    if at.isNil: -1'i64 else: at.getBiggestInt(-1)

  proc machineMemory(topology: JsonNode; id: string): int64 =
    result = -1
    for machine in topology{"machines"}.getElems:
      if machine{"id"}.getStr == id:
        return machine.figure("memory_bytes")

  template withDaemon(prefix, hostFile: string; flags: openArray[string];
                      body: untyped) =
    ## A private daemon with `hostFile` as its budget file; `env` reaches it.
    let root = scratchDir(prefix)
    let env {.inject.} = privateEnv(root / "d.sock")
    if hostFile.len > 0:
      writeFile(root / "host.toml", hostFile)
    let daemon = launchOwned(root, root / "d.sock", env,
      daemonArgs(root, root / "d.sock", flags))
    try:
      body
    finally:
      stopOwned(daemon)
      removeDir(root)

  suite "the daemon and the host file take sizes":
    test "a plain number keeps its meaning":
      for text in Plain:
        checkpoint text
        var value = 77'u64
        check parseByteCount(text, value)
        check value == uint64(parseBiggestUInt(text))
      for (text, bytes) in [("96 GiB", 103079215104'u64),
          ("500 MB", 500000000'u64), ("1_024K", 1048576'u64),
          ("0GiB", 0'u64), ("2T", 2199023255552'u64)]:
        checkpoint text
        var value = 77'u64
        check parseByteCount(text, value)
        check value == bytes
      for text in Bad:
        checkpoint text
        var value = 77'u64
        check not parseByteCount(text, value)
        check value == 77'u64

    test "the daemon's flags":
      for (memory, heavy, wantHeavy) in [("3GiB", "64M", 67108864'i64),
          ("3221225472", "67108864", 67108864'i64),
          ("3_221_225_472", "0", 0'i64)]:
        checkpoint memory & " / " & heavy
        withDaemon("rqdsize", "", ["--memory-pressure-source", "host",
            "--memory-bytes", memory, "--memory-pressure-heavy-bytes", heavy]):
          check env.query(["topology", "--json"]).
            machineMemory("local") == 3221225472'i64
          let status = env.query(["status", "--json"])
          check status.figure("budget", "memory_bytes") == 3221225472'i64
          when defined(linux) or defined(macosx):
            check env.memoryPressure.
              figure("pressure", "heavy_bytes") == wantHeavy
      withDaemon("rqdmach", "", ["--machine", "local=1000,2GiB",
          "--machine", "other=1000,1000000"]):
        let topology = env.query(["topology", "--json"])
        check topology.machineMemory("local") == 2147483648'i64
        check topology.machineMemory("other") == 1000000'i64

    test "the host file":
      const Head = "schema = \"runquota.host-config.v1\"\n[machine]\n"
      for (memory, reserved) in [("\"3GiB\"", "\"512M\""),
          ("3_221_225_472", "536870912")]:
        checkpoint memory
        withDaemon("rqdfile", Head & "memory_bytes = " & memory &
            "\ncpu_milli = 4000\n[reservation.ci]\nmemory-bytes = " &
            reserved & "\ncpu-milli = 1000\n", []):
          let status = env.query(["status", "--json"])
          check status.figure("budget", "memory_bytes") == 3221225472'i64
          check "\"memory_bytes\":536870912" in $status

    test "a bad size ends the start with the shared message":
      for (flag, bad) in [("--memory-bytes", "lots"),
          ("--memory-pressure-heavy-bytes", "1.5GiB"),
          ("--machine", "local=1000,1Gi")]:
        let root = scratchDir("rqdbad")
        defer: removeDir(root)
        let process = startProcess(daemonPath(),
          args = daemonArgs(root, root / "d.sock", [flag, bad]),
          env = privateEnv(root / "d.sock"), options = {poStdErrToStdOut})
        defer: process.close()
        let code = process.waitForExit(30_000)
        let output = process.outputStream.readAll()
        checkpoint flag & " " & bad & ": " & output
        check code == 2
        check ByteSizeForms in output
        check flag in output
