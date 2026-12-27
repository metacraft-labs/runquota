## A run names itself on its lease: `runquota run --label TEXT`.
##
## What the label is (the CLI guide's `run` table, `--label`, and LABEL in
## `run_command.nim`):
##
## * `--label TEXT` replaces the lease's default label `run <program>`, so
##   `runquota leases` shows the run's own name: a job id, a ticket.
## * It is NEVER part of the stats key. Runs with different labels and one
##   `--stats-key` are recorded, and learned, as one command.
## * It takes letters, digits and `. _ : / @ -`, 1 to 80 bytes. Anything else
##   exits 2 before anything starts.
##
## WHY: callers had only `--stats-key` to tell their runs apart, so they put
## each run's id into the key. Every run then had a key of its own, and
## RunQuota never had a second run of any key to learn a size from.
##
## Each case runs the shipped `runquota` CLI against a real private
## `runquotad`. Each has a NEGATIVE CONTROL:
##
## * `a_label_is_on_the_lease_and_never_in_the_key`: a running step with
##   `--label job-1` is listed with that label. Two more runs of the same key,
##   one labelled `job-2` and one with no label, end, and the key's summary
##   counts all three. Control: the unlabelled run's lease is listed as
##   `run sh`. Fails if the label is dropped, or if it joins the key (the key
##   would then count one run).
## * `an_unsafe_label_is_refused_before_the_command_runs`: labels with a
##   space, `;`, `|`, `&&`, `>`, a newline, a glob character, a non-ASCII
##   letter, or 81 bytes, exit 2 and name `--label`. Their command (a
##   `touch` of a marker) never runs, and neither does a `touch` inside the
##   label. Control: an 80-byte label and a label using every allowed mark
##   run the same command.
##
## NO MOCKS. The built `runquotad` runs on a private socket in a scratch
## `0700` directory (`tests/support/private_daemon_fixture`), with capture on
## and its store in that directory, so the key's runs are recorded.

import ../support/reasoned_skip

when defined(posix):
  import std/[json, os, osproc, streams, strtabs, strutils, unittest]

  import daemon_binary
  import private_daemon_fixture

  const
    SlotMilli = 1000
    HostSlots = 4
    MiB = 1024'u64 * 1024'u64
    Key = "t-run-label/one-key"
    BudgetMillis = 30_000

  type
    Fixture = object
      root, socket: string
      env: StringTableRef
      daemon: Process

  proc storeVerified(env: StringTableRef): bool =
    ## `runquota status --json` names a host id once the store is verified.
    let (code, output) = cli(env, ["status", "--json"])
    if code != 0: return false
    let start = output.find('{')
    if start < 0: return false
    try:
      let status = parseJson(output[start .. ^1])
      status.hasKey("host_id") and status["host_id"].kind == JString
    except JsonParsingError:
      false

  proc startFixture(tag: string): Fixture =
    result.root = scratchDir(tag)
    result.socket = result.root / "rq.sock"
    result.env = privateEnv(result.socket)
    # `daemonArgs` turns capture off (`--no-write-stats`), and the first case
    # counts the key's recorded runs: the store is named here and capture is
    # on, as in `t_admission_counters_in_status`.
    var args: seq[string] = @[]
    for arg in daemonArgs(result.root, result.socket,
        ["--cpu-milli", $(HostSlots * SlotMilli),
         "--memory-bytes", $(4096'u64 * MiB),
         "--observation-db", result.root / "observations.sqlite3",
         "--measurement", "capture=on"]):
      if arg != "--no-write-stats": args.add(arg)
    result.daemon = launchOwned(result.root, result.socket, result.env, args,
      what = "the private daemon")
    # The store is verified after the endpoint binds, and nothing is recorded
    # before that: wait until the daemon names its host id.
    var waited = 0
    while not storeVerified(result.env):
      if waited >= BudgetMillis:
        stopOwned(result.daemon)
        doAssert false, "the private daemon never verified its store"
      sleep(100); waited += 100

  proc stopFixture(fixture: var Fixture) =
    stopOwned(fixture.daemon)

  proc runStep(fixture: Fixture; runArgs: openArray[string];
               script: string): (int, string) =
    ## `runquota run <runArgs> -- /bin/sh -c <script>`, to its end.
    var args = @["run"]
    for arg in runArgs: args.add(arg)
    args.add(["--", "/bin/sh", "-c", script])
    let p = startProcess(cliPath(), workingDir = fixture.root,
      env = fixture.env, args = args, options = {poStdErrToStdOut})
    let output = p.outputStream.readAll()
    let code = p.waitForExit()
    p.close()
    (code, output)

  proc startStep(fixture: Fixture; runArgs: openArray[string];
                 script: string): Process =
    var args = @["run"]
    for arg in runArgs: args.add(arg)
    args.add(["--", "/bin/sh", "-c", script])
    startProcess(cliPath(), workingDir = fixture.root, env = fixture.env,
      args = args, options = {poStdErrToStdOut})

  proc finish(p: Process): int =
    discard p.outputStream.readAll()
    result = p.waitForExit()
    p.close()

  proc leaseLabels(fixture: Fixture): seq[string] =
    ## The `label` of every lease `runquota leases --json` lists.
    let (code, output) = cli(fixture.env, ["leases", "--json"])
    doAssert code == 0, "runquota leases --json failed: " & output
    proc walk(node: JsonNode; into: var seq[string]) =
      case node.kind
      of JObject:
        if node.hasKey("label") and node["label"].kind == JString and
            node.hasKey("state"):
          into.add(node["label"].getStr())
        for _, child in node: walk(child, into)
      of JArray:
        for child in node: walk(child, into)
      else: discard
    for line in output.strip().splitLines():
      if line.startsWith("{") or line.startsWith("["):
        walk(parseJson(line), result)

  proc waitForLabel(fixture: Fixture; label: string): bool =
    var waited = 0
    while waited < BudgetMillis:
      if label in fixture.leaseLabels(): return true
      sleep(100); waited += 100
    false

  proc keyRuns(fixture: Fixture; key: string): int =
    ## The runs `runquota stats summary KEY --json` counts, over profiles.
    let (code, output) = cli(fixture.env, ["stats", "summary", key, "--json"])
    if code != 0: return -1
    let parsed = parseJson(output.strip().splitLines()[^1])
    if not parsed.hasKey("profiles"): return 0
    for profile in parsed["profiles"]:
      result += profile["runs"].getInt()

  proc waitForRuns(fixture: Fixture; key: string; want: int): int =
    var waited = 0
    while waited < BudgetMillis:
      result = fixture.keyRuns(key)
      if result >= want: return
      sleep(100); waited += 100

  suite "run_label":
    test "a_label_is_on_the_lease_and_never_in_the_key":
      var fixture = startFixture("run-label-key")
      try:
        let release = fixture.root / "release"
        let hold = "while [ ! -e '" & release & "' ]; do sleep 0.05; done"
        # Labelled, and held until it is seen on its lease.
        let first = fixture.startStep(["--stats-key", Key, "--label", "job-1"],
          hold)
        check fixture.waitForLabel("job-1")
        writeFile(release, "")
        check first.finish() == 0
        removeFile(release)
        # CONTROL: the same key with no label is listed as `run sh`.
        let plain = fixture.startStep(["--stats-key", Key], hold)
        check fixture.waitForLabel("run sh")
        check "job-1" notin fixture.leaseLabels()
        writeFile(release, "")
        check plain.finish() == 0
        # A second label, same key.
        let (code, output) = fixture.runStep(
          ["--stats-key", Key, "--label", "job-2"], "true")
        check code == 0
        if code != 0: echo output
        # One key, three runs: the label is not in it.
        check fixture.waitForRuns(Key, 3) == 3
        check fixture.keyRuns(Key & "job-1") <= 0
      finally:
        stopFixture(fixture)

    test "an_unsafe_label_is_refused_before_the_command_runs":
      var fixture = startFixture("run-label-refused")
      try:
        let marker = fixture.root / "ran"
        let inLabel = fixture.root / "in-label"
        let touch = "touch '" & marker & "'"
        for bad in ["a b", "x;touch " & inLabel, "x|touch " & inLabel,
                    "x&&touch " & inLabel, "x>" & inLabel,
                    "x\ntouch " & inLabel, "a*", "\xC3\xA9t\xC3\xA9", "",
                    repeat('a', 81)]:
          let (code, output) = fixture.runStep(["--label", bad], touch)
          check code == 2
          check "runquota run: --label" in output
          check not fileExists(marker)
          check not fileExists(inLabel)
        # CONTROL: 80 bytes, and every allowed mark, run the command.
        for good in [repeat('a', 80), "Job_1.a:b/c@d-e"]:
          let (code, output) = fixture.runStep(
            ["--stats-key", Key, "--label", good], touch)
          check code == 0
          if code != 0: echo output
          check fileExists(marker)
          removeFile(marker)
      finally:
        stopFixture(fixture)
else:
  platformUnavailable("t_run_label", "Linux and macOS",
    "the cases drive /bin/sh steps against a private Unix-socket daemon; " &
    "the label flag itself is platform-neutral")
