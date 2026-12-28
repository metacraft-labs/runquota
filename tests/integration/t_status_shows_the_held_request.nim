## `runquota status` shows the request the `starvation` rule holds for, and a
## waiting request that fits the free capacity says that the room is kept
## for it.
##
## THE GAP. A starved request that does not fit becomes the HELD request: the
## capacity freed from then on is collected for it, and a request behind it
## is granted only within its backfill room and allowance. The daemon kept
## all of that, but `status` showed none of it, and every request waiting
## behind the hold said "candidate does not fit current CPU, memory, IO, or
## pool budget", also those that fit the free capacity. So a queue could
## not be read: nothing said which request the room was kept for.
##
## THE RULE. `status --json` carries `backfill_hold`: the held lease, what it
## asks, when the HOLD began (not when it was queued; its queue wait is
## beside it), what its machine had free and what work behind it may still
## take (the allowance), all from the same admission pass as the queue
## diagnostics; `null` with no hold. `runquota status` prints the same as
## `backfill_hold:` and `backfill_room:` lines. A request that fits the free
## capacity but not the hold's room says "fits, but room is being kept for
## request N". Shown only: no admission decision changes (the in-process
## hold tests, `t_starvation_hold_backfills_within_its_room`, judge those).
##
## NO MOCKS. The shipped CLI and a real private `runquotad` on a scratch
## socket: 4 CPUs, 4096 MiB, max-wait 300 ms. Real `/bin/sh` children.
## ISOLATION: `private_daemon_fixture`'s fresh 0700 directory and private
## endpoint policy; only processes this file started are signalled.
##
## THE FIGURES. A holds 1500 MiB (2596 MiB free). B asks 3000 MiB: it does
## not fit, starves and is held; its room is 4096 - 3000 = 1096 MiB and its
## allowance the 2596 MiB free when the hold began. C asks 1500 MiB: it fits
## the free 2596 MiB but not the room, so it waits behind the hold and says
## so. D asks 300 MiB: it fits all three and is granted, so the allowance is
## 2296 MiB from then on (never given back). E asks 3000 MiB too, queued
## after B and BEFORE C (starved requests go oldest first, so E is the next
## one held, and C is not granted ahead of it). When B leaves the queue the
## hold passes to E, C fits the free 2596 MiB but not E's 1096 MiB room, and
## C's text names E and no longer B. When A ends, E is granted, C is held
## until E ends, then C is granted, and the hold is over.
##
## Mutations: no `backfill_hold` in the status JSON turns the figures red; a
## diagnostic that names a fixed request (or keeps the first one) turns the
## passing hold red; no record of the requests behind the hold leaves C with
## the old text and turns its check red.

when defined(posix):
  import std/[json, os, osproc, streams, strutils, times, unittest]

  import daemon_binary
  import private_daemon_fixture

  const MiB = 1024'i64 * 1024'i64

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

  proc leaseWith(env: auto; label: string): JsonNode =
    ## The `leases --json` row labelled `label`, or nil.
    let table = parseJson(cli(env, ["leases", "--json"]).output)
    let rows = if table.kind == JArray: table else: table{"leases"}
    if rows.isNil or rows.kind != JArray:
      return nil
    for row in rows:
      if row{"label"}.getStr() == label:
        return row
    nil

  proc stateOf(env: auto; label: string): string =
    let row = env.leaseWith(label)
    if row.isNil: "" else: row{"state"}.getStr()

  proc textOf(env: auto; label: string): string =
    ## The row's queue diagnostic, message and detail, as one string.
    let row = env.leaseWith(label)
    if row.isNil: "" else: $row{"diagnostic"}

  proc idOf(env: auto; label: string): int64 =
    let row = env.leaseWith(label)
    if row.isNil: -1'i64 else: row{"id"}.getBiggestInt()

  proc waitUntil(condition: proc (): bool; seconds = 20): bool =
    let deadline = epochTime() + float(seconds)
    while epochTime() < deadline:
      if condition():
        return true
      sleep(50)
    false

  proc hold(env: auto): JsonNode =
    ## `backfill_hold`, or a JSON null when the daemon reports none (so a
    ## daemon without it fails the checks below rather than crashing them).
    let node = parseJson(cli(env, ["status", "--json"]).output){"backfill_hold"}
    if node.isNil: newJNull() else: node

  proc acquire(env: auto; label, mem, script: string): Process =
    startProcess(cliPath(), env = env, args = ["acquire", "--cpu", "500",
      "--mem", mem, "--label", label, "--", "/bin/sh", "-c", script],
      options = {poStdErrToStdOut})

  let root = scratchDir("rqheldstatus")
  let socket = root / "d.sock"
  let env = privateEnv(socket)
  let daemon = launchOwned(root, socket, env,
    daemonArgs(root, socket, ["--cpu-milli", "4000",
      "--memory-bytes", $(4096'i64 * MiB),
      "--admission-max-wait-millis", "300"]))

  suite "status shows the held request":
    test "the held request, its free room and allowance, the text of a " &
        "request behind it, a hold that passes on, and its end":
      check hold(env).kind == JNull
      let flag = root / "holder-holds"
      writeFile(flag, "")
      let holder = acquire(env, "holder", "1500MiB",
        "while [ -e " & quoteShell(flag) & " ]; do sleep 0.05; done")
      check waitUntil(proc (): bool = env.stateOf("holder") == "running")
      let big = acquire(env, "big", "3000MiB", "echo big-ran")
      check waitUntil(proc (): bool = env.stateOf("big") == "queued")
      sleep(800) # past max-wait: it is starved
      # The next large request, queued before C so that it is the one held
      # once B leaves (starved requests go oldest first).
      let other = acquire(env, "other", "3000MiB", "echo other-ran")
      check waitUntil(proc (): bool = env.stateOf("other") == "queued")
      let behind = acquire(env, "behind", "1500MiB", "echo behind-ran")
      check waitUntil(proc (): bool = env.stateOf("behind") == "queued")
      let bigId = env.idOf("big")
      check waitUntil(proc (): bool =
        let h = hold(env)
        h.kind == JObject and h{"lease_id"}.getBiggestInt() == bigId)
      # It fits the free 2596 MiB but not the 1096 MiB room: it says so.
      check waitUntil(proc (): bool =
        "fits, but room is being kept for request " & $bigId in
          env.textOf("behind"))
      checkpoint "behind: " & env.textOf("behind")
      check "held for" in env.textOf("big")
      # A light request fits the room and the allowance: granted, and the
      # allowance keeps its grant. Started as the others are (`acquire`):
      # `runquota run` takes no `--cpu`.
      let light = acquire(env, "light", "300MiB", "echo light-ran")
      let lightDone = light.waitFor(30)
      let lightText = if lightDone.done: light.outputStream.readAll() else: ""
      light.close()
      checkpoint "light: " & lightText
      check lightDone.done and lightDone.code == 0
      # The figures of the pass that handled the light request's release:
      # 2596 MiB free again, the allowance keeping its 300 MiB.
      check waitUntil(proc (): bool =
        let x = hold(env)
        x.kind == JObject and
          x{"free"}{"memory_bytes"}.getBiggestInt() == 2596'i64 * MiB)
      let h = hold(env)
      checkpoint "backfill_hold: " & $h
      check h.kind == JObject
      if h.kind == JObject:
        check h["lease_id"].getBiggestInt() == bigId
        check h["asks"]["memory_bytes"].getBiggestInt() == 3000'i64 * MiB
        check h["asks"]["cpu_milli"].getBiggestInt() == 500
        check h["allowance"]["memory_bytes"].getBiggestInt() == 2296'i64 * MiB
        check h["free"]["memory_bytes"].getBiggestInt() == 2596'i64 * MiB
        check h["stats_key"].kind == JString
        check h.hasKey("session_group")
        check h["held_millis"].getBiggestInt() >= 0
        let heldFor = h["held_millis"].getBiggestInt()
        check h["queued_millis"].getBiggestInt() >= heldFor
        check h["held_since_unix_millis"].getBiggestInt() >
          int64(epochTime() * 1000.0) - 60_000
        check h["waiting_behind"].getBiggestInt() >= 1
      let text = cli(env, ["status"]).output
      checkpoint "status: " & text
      check "backfill_hold: lease " & $bigId in text
      check "backfill_room: free cpu" in text
      # THE HOLD PASSES ON: the first held request leaves the queue; the
      # next starved one that does not fit is held, and no waiting text
      # keeps the old number.
      let otherId = env.idOf("other")
      # E must be starved when B leaves, or nothing is held in that pass and
      # C, which fits the free capacity, is granted at once (as it should
      # be). The steps above can take less than max-wait, so wait past it.
      sleep(800)
      check env.stateOf("behind") == "queued"
      big.kill()
      discard big.waitForExit(5_000)
      big.close()
      check waitUntil(proc (): bool = env.stateOf("big") notin ["queued"])
      check waitUntil(proc (): bool =
        let h = hold(env)
        h.kind == JObject and h{"lease_id"}.getBiggestInt() == otherId)
      check waitUntil(proc (): bool =
        "fits, but room is being kept for request " & $otherId in
          env.textOf("behind"))
      checkpoint "behind after: " & env.textOf("behind")
      check "request " & $bigId notin env.textOf("behind")
      check "backfill_hold: lease " & $otherId in cli(env, ["status"]).output
      # THE HOLD ENDS: the holder releases, the held request is granted and
      # runs, then the one behind it; no hold is left.
      removeFile(flag)
      check holder.waitFor(30).done
      holder.close()
      let otherDone = other.waitFor(30)
      other.close()
      check otherDone.done and otherDone.code == 0
      let behindDone = behind.waitFor(30)
      behind.close()
      check behindDone.done and behindDone.code == 0
      check waitUntil(proc (): bool = hold(env).kind == JNull)
      check "backfill_hold: none" in cli(env, ["status"]).output

  stopOwned(daemon)
  removeDir(root)
