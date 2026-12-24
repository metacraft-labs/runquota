## A command with no successful run waits for memory room for its cap, and
## that wait does not block the queue behind it.
##
## THE DEFECT. A command with no successful peak recorded is capped at the
## memory not promised to other work when it is granted (basis `budget`).
## It reserves only what it asks -- the default when it asks nothing -- so
## it fits into almost no room, and that almost-no-room becomes a cap that
## kills it at once. On a shared host two steps were granted with 307.8 MiB
## left of a 106.7 GiB budget and killed (exit 137).
##
## THE RULE. Such a request is not granted while that room is below what it
## is known to need: a floor (1 GiB, or a sixteenth of a smaller machine's
## budget), the command's conservative figure, and its largest recorded
## peak, killed runs included. It waits, saying so. A request that states
## its expected peak is judged by its statement alone: neither the floor
## nor a larger peak recorded for the command holds it.
##
## AND THE QUEUE MOVES. Waiting for room, the request may starve and be
## held; what fits behind it is still granted within the backfill room,
## which counts the room it waits for.
##
## NO MOCKS. The shipped CLI and a real private `runquotad` on a scratch
## socket: 4 CPUs, 4096 MiB (a floor of 256 MiB), max-wait 300 ms. Real
## `/bin/sh` children. ISOLATION: `private_daemon_fixture`'s fresh 0700
## directory and private endpoint policy; only processes this file started
## are signalled.

when defined(posix):
  import std/[json, os, osproc, streams, strutils, times, unittest]

  import daemon_binary
  import private_daemon_fixture

  proc waitFor(process: Process; seconds: int): tuple[done: bool; code: int] =
    ## The exit code within `seconds`, or not done (the process is killed,
    ## so a test that fails does not leave it behind).
    let deadline = epochTime() + float(seconds)
    while epochTime() < deadline:
      let code = process.peekExitCode()
      if code != -1:
        return (true, code)
      sleep(50)
    process.kill()
    discard process.waitForExit(5_000)
    (false, -1)

  proc rowWith(table, needle: string): string =
    ## The JSON object of the first lease whose text holds `needle`, or "".
    for row in table.split("{\"id\":"):
      if needle in row:
        return row
    ""

  proc recentPeakOf(estimates, key: string): int64 =
    ## The recorded recent peak of `key`, or -1 when it has no row.
    for row in parseJson(estimates)["estimates"]:
      if row["command_stats_id"].getStr() == key:
        return row["recent_peak_memory_bytes"].getBiggestInt()
    -1

  proc stateOf(row: string): string =
    let at = row.find("\"state\":\"")
    if at < 0: return ""
    let start = at + "\"state\":\"".len
    row[start ..< row.find('"', start)]

  proc waitForState(env: auto; needle, state: string): bool =
    for _ in 0 ..< 400:
      if cli(env, ["leases", "--json"]).output.rowWith(needle).stateOf ==
          state:
        return true
      sleep(25)
    false

  let root = scratchDir("rqcaproom")
  let socket = root / "d.sock"
  let env = privateEnv(socket)
  let daemon = launchOwned(root, socket, env,
    daemonArgs(root, socket, ["--cpu-milli", "4000",
      "--memory-bytes", $(4096'u64 * 1024 * 1024),
      "--admission-max-wait-millis", "300"]))

  suite "a first run waits for memory room":
    test "no room for its cap: it waits, saying so; what fits behind it " &
        "is granted; it runs once the room is there":
      # One earlier run of `declared-key` that used well over the 146 MiB
      # left below, so that key has a recorded peak its next statement is
      # smaller than.
      let large = cli(env, ["run", "--mem", "32MiB", "--stats-key",
        "declared-key", "--", "/bin/sh", "-c",
        "x=$(head -c 260000000 /dev/zero | tr '\\0' a); echo ${#x}"])
      checkpoint "large: " & large.output
      check large.code == 0
      let recorded = cli(env, ["estimates", "--json"]).output
        .recentPeakOf("declared-key")
      checkpoint "recorded peak: " & $recorded
      check recorded > 200'i64 * 1024 * 1024
      let fillerFlag = root / "filler-holds"
      writeFile(fillerFlag, "")
      # 3950 MiB of 4096 held: 146 MiB left, below the 256 MiB floor.
      let filler = startProcess(cliPath(), env = env, args = ["acquire",
        "--cpu", "1000", "--mem", "3950MiB", "--label", "filler", "--",
        "/bin/sh", "-c",
        "while [ -e " & quoteShell(fillerFlag) & " ]; do sleep 0.05; done"],
        options = {poStdErrToStdOut})
      check waitForState(env, "\"label\":\"filler\"", "running")
      # A first run of a fresh key asking 64 MiB: it fits the ledger, and
      # before the rule it was granted with a 146 MiB cap.
      let fresh = startProcess(cliPath(), env = env, args = ["acquire",
        "--cpu", "1000", "--mem", "64MiB", "--stats-key", "first-run-key",
        "--label", "fresh", "--", "/bin/sh", "-c", "echo fresh-ran"],
        options = {poStdErrToStdOut})
      check waitForState(env, "\"label\":\"fresh\"", "queued")
      sleep(800) # past max-wait: it is the starved request now
      let waiting = cli(env, ["leases", "--json"]).output
        .rowWith("\"label\":\"fresh\"")
      checkpoint "fresh: " & waiting
      check waiting.stateOf == "queued"
      check "waiting for memory room" in waiting
      # A run that states its expected peak (32 MiB) behind it: judged by
      # its statement and not by the larger peak recorded above, it fits
      # the room left, and the held request does not stop it.
      let declared = startProcess(cliPath(), env = env, args = ["run",
        "--mem", "32MiB", "--expect-mem", "32MiB", "--stats-key",
        "declared-key", "--", "/bin/sh", "-c", "echo declared-ran"],
        options = {poStdErrToStdOut})
      let declaredDone = declared.waitFor(30)
      let declaredText =
        if declaredDone.done: declared.outputStream.readAll() else: ""
      declared.close()
      checkpoint "declared: " & declaredText
      check declaredDone.done and declaredDone.code == 0
      check "declared-ran" in declaredText
      check cli(env, ["leases", "--json"]).output
        .rowWith("\"label\":\"fresh\"").stateOf == "queued"
      # The room comes back: the first run is granted and runs.
      removeFile(fillerFlag)
      check filler.waitFor(30).done
      filler.close()
      let freshDone = fresh.waitFor(30)
      let freshText = if freshDone.done: fresh.outputStream.readAll() else: ""
      fresh.close()
      checkpoint "fresh output: " & freshText
      check freshDone.done and freshDone.code == 0
      check "fresh-ran" in freshText

  stopOwned(daemon)
  removeDir(root)
