## What a power loss may have cost is recorded, never silent: the hub's
## checkpoints in `hub_checkpoints`, and the `possibly-lost` window recorded
## at the next start. The hub does not fsync its inserts, so a power loss can
## lose batches it acknowledged; that loss is accepted for this data, but it
## must show as a gap, never pass for a quiet period.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Checkpoints are read newest by sequence, not by time: after the clock
##   went back, the later row is still the one read. Mutations: the
##   `stopped` mark not written; rows ordered by their time.
## * What a start records, case by case, is `t_hub_durability_at_start`'s.
##   It was a case of this file until a loaded host ran the file past the
##   runner's per-file bound; why, and what it measured, is that file's
##   header.
## * The binary: `serve` writes a checkpoint before it listens and one per
##   interval after; SIGTERM (and, last, SIGINT) stops it with exit 0 and a `stopped` one, and
##   a restart records nothing; SIGKILL after periodic checkpoints leaves a
##   `running` one under this boot, and a restart records nothing; a newer
##   checkpoint under another boot id, and a restart records the window
##   and says so on stderr. Mutations: no signal handling (SIGTERM kills
##   the hub, leaving `running`); periodic checkpoints marked `stopped`.
## * A store made before the durability record (hub schema revision 2,
##   with batches) is upgraded at start: `hub_checkpoints` is created,
##   `lost_until_unix_millis` is added, the batches are kept (their new
##   column reads 0), both revisions are recorded, and the first start
##   records a window from the oldest batch, the one the store cannot rule
##   out. Mutation: `hub_checkpoints` left out of the hub's tables. (The
##   missing column is no longer this case's to guard: since hub schema
##   revision 4, a store below it is rebuilt into the current form, which
##   carries the column, before columns are added. Disabling the add is
##   caught by t_hub_schema's "a column the store gained is added", on a
##   store already at the current revision.)
## * The interval is refused above 300 s, ClickHouse's merge margin.
## * NOT GUARDED BY A TEST: the `sync()` before each checkpoint, and the
##   one after the start's. Only a power loss tells them apart, and a test
##   cannot make one; review guards them.
##
## NO MOCKS: a real ClickHouse server, the built binary, real signals. A
## reboot cannot be made in a test, so the reboot cases insert the
## checkpoint as the previous boot would have left it, with another boot
## id: the boot id is the hub's one input about the host restarting, read
## from the file the kernel provides.

import std/[monotimes, os, osproc, posix, streams, strutils, tempfiles, times,
  unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import runquota_observation_store
import support/[clickhouse_fixture, durability_fixture, hub_fixture]

const hubd = currentSourcePath().parentDir.parentDir / "build" / "bin" /
  "runquota-hubd"

# HOW LONG THE BINARY CASE WAITS FOR A CHECKPOINT. Every checkpoint the
# hub writes, at start, once per interval and at a stop, is a `sync()` of
# the WHOLE host and then two ClickHouse round trips (`writeCheckpoint`).
# On an idle host that takes milliseconds. On a loaded one the `sync()`
# waits for every other tenant's dirty pages as well: measured on a shared
# 32-thread Linux CI host on 2026-12-21, a bare `sync` took 8 s at load
# average 17. So a fixed short wait fails on a slow host while the hub is
# checkpointing correctly. Both did: in a full hub suite at load average
# 38-55 on 32 threads (2026-12-18), the periodic wait of 10 s ran out; and
# alone, at load average 48-86 with another process keeping 512 MiB of
# dirty pages in flight (2026-12-21), none of the two periodic checkpoints
# arrived within the 10 s, and the 30 s a stop was given ran out too (the
# hub killed, 137).
#
# So each wait is what the hub needs on an idle host plus
# `slowCheckpointMarginMillis`, 120 s: twelve times the wait that failed.
# With it the same reproduction passed twice, the whole case in 104 s and
# in 263 s. A host where one checkpoint takes longer than that cannot run
# this suite anyway: its ten or so checkpoints would pass the runner's per-file
# bound. Waiting longer costs nothing when the hub works, because each
# wait ends as soon as what it waits for happens; it costs only when the
# hub is broken, and then the case still fails. A wait also ends at once
# if the hub exits. The clock is the monotonic one, not a count of
# sleeps: the queries between sleeps are slow exactly when the host is.
#
# Each wait leaves a checkpoint saying what arrived in how long, and
# whether the hub was still running, so a failure tells a slow host (some
# arrived, late) from a hub that stopped checkpointing (none arrived, the
# hub running) or one that died (it had ended).
#
# Only the serve that tests the periodic checkpoints runs with a short
# interval (`periodicIntervalMillis`). The others run with the longest one
# the hub takes, so they write no periodic checkpoint while the case
# runs: on a loaded host a hub syncing back to back makes every stop wait
# for a sync already in flight, as well as for its own.
const
  slowCheckpointMarginMillis = 120_000
  periodicIntervalMillis = 1_000
  periodicWanted = 2
  periodicDeadline = initDuration(milliseconds =
    periodicWanted * periodicIntervalMillis + slowCheckpointMarginMillis)
  stopDeadline = initDuration(milliseconds = slowCheckpointMarginMillis)

suite "the hub's durability record":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_hub_durability_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  test "checkpoints are read newest by sequence":
    let (db, _, _) = freshHub(ch.client)
    var read: Checkpoint
    check not db.readCheckpoint(read)
    for stopped in [false, true]:
      let written = Checkpoint(atUnixMillis: Now, bootId: "boot-a",
        stopped: stopped)
      db.writeCheckpoint(written)
      check db.newest() == written
    # The clock went back: the later row, at an earlier time, is newest.
    let later = Checkpoint(atUnixMillis: Now - 60_000, bootId: "boot-a")
    db.writeCheckpoint(later)
    check db.newest() == later
    db.writeCheckpoint(Checkpoint(atUnixMillis: 5))
    check db.newest() == Checkpoint(atUnixMillis: 5)

  test "a revision-2 store is upgraded, keeping its batches":
    let (db, one, two) = freshHub(ch.client)
    db.batch(one, Now - 5_000)
    db.batch(two, Now - 9_000)
    # The store as revision 2 left it: no checkpoints table, no window
    # column, and revision 2 the newest recorded.
    discard db.execute("DROP TABLE hub_checkpoints")
    # (The time aliases came with revision 4; one reads the window column,
    # so it goes first.)
    discard db.execute("ALTER TABLE ingest_batches DROP COLUMN lost_until, " &
      "DROP COLUMN received_at, DROP COLUMN lost_until_unix_millis")
    discard db.execute("TRUNCATE TABLE hub_schema")
    discard db.execute("INSERT INTO hub_schema (spine_version, " &
      "hub_revision) VALUES (" & $spineSchemaVersion & ", 2)")
    check db.execute("SELECT count() FROM system.tables WHERE database = " &
      "currentDatabase() AND name = 'hub_checkpoints' FORMAT TSV").strip() ==
      "0"

    check createFleetSchema(ch.client, db.database) == ""
    check db.execute("SELECT hub_revision FROM hub_schema ORDER BY " &
      "hub_revision FORMAT TSV").strip() == "2\n" & $hubSchemaRevision
    check db.execute("SELECT fleet_name, received_at_unix_millis, " &
      "lost_until_unix_millis FROM ingest_batches ORDER BY fleet_name " &
      "FORMAT TSV").strip() == "one\t" & $(Now - 5_000) & "\t0\n" &
      "two\t" & $(Now - 9_000) & "\t0"
    var read: Checkpoint
    check not db.readCheckpoint(read)

    let window = db.recoverDurability("boot-a", Now)
    check window.found
    check window.fromUnixMillis == Now - 9_000
    check db.possiblyLost() == "one\thost-one\t" & $(Now - 9_000) & "\t" &
      $Now & "\ntwo\thost-two\t" & $(Now - 9_000) & "\t" & $Now & "\n"
    check db.newest() == Checkpoint(atUnixMillis: Now, bootId: "boot-a")

  test "the binary: its checkpoints, a stop, a kill, a reboot":
    check fileExists(hubd)
    writeFile(dir / "password", ch.client.password & "\n")
    let connection = @["--clickhouse", ch.client.endpoint,
      "--clickhouse-user", ch.client.user,
      "--clickhouse-password-file", dir / "password",
      "--database", "fleet"]
    let scratch = dir / "scratch"
    for words in [@["schema", "--scratch", scratch],
                  @["hosts", "add", "one", "--host-id", "host-one"]]:
      let p = startProcess(hubd, args = words & connection,
        options = {poStdErrToStdOut})
      checkpoint p.outputStream.readAll()
      check p.waitForExit() == 0
      p.close()
    var db = ch.client
    db.database = "fleet"
    let boot = currentBootId()
    check boot.len > 0

    proc serve(intervalMillis = maxCheckpointIntervalMillis):
        (Process, string) =
      ## A started hub, and what it printed before it listened. See HOW
      ## LONG THE BINARY CASE WAITS for the interval.
      let server = startProcess(hubd, args = @["serve", "--listen",
        "127.0.0.1:0", "--scratch", scratch,
        "--checkpoint-interval-millis", $intervalMillis] & connection,
        options = {poStdErrToStdOut})
      var said = ""
      try:
        while true:
          let line = server.outputStream.readLine()
          said.add(line & "\n")
          if line.startsWith("listening on "):
            break
      except IOError:
        said.add("(the hub ended before it listened)\n")
      checkpoint said
      (server, said)

    proc ends(server: Process; what: string): int =
      ## How `server` exited after `what`. A stop writes a last checkpoint
      ## first, so the wait is `stopDeadline` (HOW LONG THE BINARY CASE
      ## WAITS); a hub still running then is killed, and reads 137.
      let started = getMonoTime()
      while server.running and getMonoTime() - started < stopDeadline:
        sleep(100)
      let ranOut = server.running
      if ranOut:
        server.kill()
      result = server.waitForExit()
      server.close()
      checkpoint what & ": " & (if ranOut: "still running, killed, " else:
        "exited " & $result & ", ") & "after " &
        $(getMonoTime() - started).inMilliseconds & " ms (deadline " &
        $stopDeadline.inMilliseconds & " ms)"

    proc checkpoints(): int =
      # By sequence: merges collapse the rows themselves.
      parseInt(db.execute("SELECT max(sequence) FROM hub_checkpoints").strip())

    let tooLong = startProcess(hubd, args = @["serve", "--listen",
      "127.0.0.1:0", "--scratch", scratch, "--checkpoint-interval-millis",
      $(maxCheckpointIntervalMillis + 1)] & connection,
      options = {poStdErrToStdOut})
    # Bounded: a hub that took the interval would serve until killed.
    var tooLongWaited = 0
    while tooLong.running and tooLongWaited < 30_000:
      sleep(100)
      tooLongWaited += 100
    if tooLong.running:
      tooLong.kill()
    check tooLong.waitForExit() == 2
    check "from 1000 to" in tooLong.outputStream.readAll()
    tooLong.close()

    var (server, said) = serve()
    check "listening on" in said
    let first = db.newest()
    check first == Checkpoint(atUnixMillis: first.atUnixMillis, bootId: boot)
    server.terminate()
    check server.ends("SIGTERM") == 0
    check db.newest().stopped

    (server, said) = serve(periodicIntervalMillis)
    check "may be lost" notin said
    # Periodic checkpoints: at least two more. See HOW LONG THE BINARY
    # CASE WAITS for the deadline.
    let before = checkpoints()
    let started = getMonoTime()
    var arrived = 0
    var ranThrough = true
    while true:
      arrived = checkpoints() - before
      ranThrough = server.running
      if arrived >= periodicWanted or not ranThrough or
          getMonoTime() - started >= periodicDeadline:
        break
      sleep(200)
    let took = (getMonoTime() - started).inMilliseconds
    checkpoint "periodic checkpoints: " & $arrived & " of " &
      $periodicWanted & " arrived in " & $took & " ms (interval " &
      $periodicIntervalMillis & " ms, deadline " &
      $periodicDeadline.inMilliseconds & " ms); the hub " &
      (if ranThrough: "was still running" else: "had ended")
    check arrived >= periodicWanted
    server.kill()
    discard server.ends("SIGKILL after periodic checkpoints")
    check db.newest().bootId == boot
    check not db.newest().stopped

    (server, said) = serve()
    check "may be lost" notin said
    check db.possiblyLost() == ""
    server.kill()
    discard server.ends("SIGKILL")

    let lastRun = db.newest()
    db.writeCheckpoint(Checkpoint(atUnixMillis: lastRun.atUnixMillis,
      bootId: "a-boot-before-this-one"))
    (server, said) = serve()
    check "may be lost" in said
    check db.possiblyLost().startsWith("one\thost-one\t" &
      $lastRun.atUnixMillis & "\t")
    # SIGINT stops it like SIGTERM.
    check posix.kill(Pid(server.processID), SIGINT) == 0
    check server.ends("SIGINT") == 0
    check db.newest().stopped
