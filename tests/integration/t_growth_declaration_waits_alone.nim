## A growth declaration that waits for the store holds up nobody else.
##
## THE RULE. `runquota expect-growth <id> --to SIZE` is answered once the
## declaration is committed to the estimate store, and that commit waits for
## whoever holds the store's write lock. The daemon waits without its own
## lock: status, grants and releases go on, and the declaration before the
## new one stays in force until the new one is recorded. Declarations wait
## for one another, so the limits on their number hold.
##
## Mutations: recording under the daemon's lock (`handleRequest` for every
## `ExpectGrowth`) fails the first case; dropping `growthLock` fails the
## second, where two take the last place.
##
## NO MOCKS. A real private `runquotad`, the shipped CLI, a real estimate
## store and a real `sqlite3` process that holds its write lock
## (`sqlite_lock_holder`), released well inside the 5 s busy timeout.
## ISOLATION: `private_daemon_fixture`'s fresh 0700 directory and private
## endpoint policy; only processes this file started are signalled.

when defined(posix):
  import std/[json, monotimes, os, osproc, posix, streams, strtabs, strutils,
    times, unittest]

  import daemon_binary
  import private_daemon_fixture
  from runquota_daemon/memory_caps import DeclarationScope
  import runquota_persistence
  import sqlite_lock_holder

  const
    MiB = 1024'u64 * 1024'u64
    Share = 256
      ## `MaxDeclarationsPerUid`, written out: the figure is the rule.

  proc millisSince(began: MonoTime): int64 =
    (getMonoTime() - began).inMilliseconds

  proc declare(env: StringTableRef; id: string): Process =
    startProcess(cliPath(), env = env,
      args = ["expect-growth", id, "--to", "8G"],
      options = {poStdErrToStdOut})

  proc finish(process: Process): tuple[code: int; output: string] =
    result.code = process.waitForExit(30_000)
    result.output = process.outputStream.readAll()
    process.close()

  proc declaredCap(env: StringTableRef; id: string): BiggestInt =
    let shown = cli(env, ["expect-growth", id, "--json"])
    parseJson(shown.output){"declared_cap_bytes"}.getBiggestInt

  proc declarations(path: string): int =
    for row in loadLearnedEstimates(path):
      if row.declaredCapBytes > 0'u64: inc result

  template withDaemon(seeded: int; body: untyped) =
    let root {.inject.} = scratchDir("rqgrowth")
    let socket = root / "d.sock"
    let env {.inject.} = privateEnv(socket)
    let store {.inject.} = root / "est.sqlite"
    block:
      # The schema and `seeded` declarations of this user, before the daemon
      # reads the store.
      let writer = startEstimateStore(store)
      for index in 1 .. max(seeded, 1):
        check writer.writeEstimateNow(LearnedEstimateRow(
          scope: DeclarationScope, commandStatsId: "seeded-" & $index,
          declaredCapBytes: 512'u64 * MiB, declaredByUid: uint64(getuid()),
          declaredUnixMillis: 1_790_000_000_000'u64,
          updatedUnixMillis: 1_790_000_000_000'u64)) == ""
      writer.stopEstimateStore()
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    let daemon = launchOwned(root, socket, env, daemonArgs(root, socket,
      ["--cpu-milli", "1000"]))
    defer:
      daemon.stopOwned()
      removeDir(root)
    let ready = root / "lock-ready"
    let holder {.inject.} = startSqliteLockHolder(store, ready)
    require awaitSqliteLock(ready)
    body

  suite "a growth declaration waits alone":
    test "others are served while it waits for the store":
      withDaemon(1):
        let began = getMonoTime()
        let declaring = env.declare("grow")
        sleep(700)
        # GUARD: it is waiting, before and after what the others ask.
        check declaring.running
        for _ in 1 .. 3:
          let asked = getMonoTime()
          check cli(env, ["daemon", "status"]).code == 0
          check asked.millisSince() < 700
        check env.declaredCap("grow") == 0
        # Granted, run and released: the host has one CPU, so the second run
        # needs the first one's release.
        for _ in 1 .. 2:
          let ran = cli(env, ["run", "--width", "1", "--mem", "1MiB",
            "--stats-key", "beside", "--", "/bin/sh", "-c",
            "echo beside-ran"])
          check ran.code == 0
          check "beside-ran" in ran.output
        check declaring.running
        echo "held the store for ", began.millisSince(), " ms"
        releaseSqliteLock(holder)
        let declared = declaring.finish()
        checkpoint(declared.output)
        check declared.code == 0
        check env.declaredCap("grow") == BiggestInt(8'u64 * 1024 * MiB)
        check store.declarations == 2

    test "two that wait together cannot both take the last place":
      if getuid() == Uid(0):
        skip()
      else:
        withDaemon(Share - 1):
          let first = env.declare("first")
          let second = env.declare("second")
          sleep(700)
          check first.running
          check second.running
          releaseSqliteLock(holder)
          let answers = [first.finish(), second.finish()]
          checkpoint(answers[0].output & answers[1].output)
          check (answers[0].code == 0) != (answers[1].code == 0)
          check store.declarations == Share
          check cli(env, ["expect-growth", "seeded-1", "--reset"]).code == 0
          check store.declarations == Share - 1
