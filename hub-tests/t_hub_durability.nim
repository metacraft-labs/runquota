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
## * At start: the store's first start records nothing; a clean stop
##   nothing; the same boot nothing; another boot, or a boot id that cannot
##   be read (at either end), a window from the checkpoint to this start;
##   no checkpoint beside recorded batches a window from the OLDEST batch;
##   a clock that went back gives a window clamped to this start, saying
##   so. Mutations: the boot ids not compared; two unreadable boot ids
##   taken as the same boot; the stop not honoured; the no-checkpoint case
##   dropped (a lost checkpoint would be silent); the window not recorded;
##   no checkpoint at start; no clamp.
## * The window is one `possibly-lost` row per registered host, with its
##   end; the next start under the same boot records nothing more.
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

import std/[os, osproc, posix, streams, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import runquota_observation_store
import support/[clickhouse_fixture, hub_fixture]

const hubd = currentSourcePath().parentDir.parentDir / "build" / "bin" /
  "runquota-hubd"

proc possiblyLost(db: ClickHouse): string =
  db.execute("SELECT fleet_name, host_id, received_at_unix_millis, " &
    "lost_until_unix_millis FROM ingest_batches WHERE outcome = '" &
    possiblyLostOutcome & "' ORDER BY fleet_name FORMAT TSV")

proc batch(db: ClickHouse; host: RegisteredHost; at: int64) =
  db.recordBatch(IngestBatch(fleetName: host.fleetName, hostId: host.hostId,
    receivedAtUnixMillis: at, digest: "d", artifactBytes: 100,
    formatVersion: 1, outcome: acceptedOutcome))

proc newest(db: ClickHouse): Checkpoint =
  doAssert db.readCheckpoint(result)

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

  test "what a start records, case by case":
    let later = Now + 600_000
    for (name, previous, previousAt, previousBoot, bootId, want) in [
        ("first start", "", 0'i64, "", "boot-a", "none"),
        ("clean stop", "stopped", Now, "boot-a", "boot-b", "none"),
        ("same boot", "running", Now, "boot-a", "boot-a", "none"),
        ("another boot", "running", Now, "boot-a", "boot-b", "checkpoint"),
        ("boot id unreadable", "running", Now, "boot-a", "", "checkpoint"),
        ("boot id unreadable both times", "running", Now, "", "",
         "checkpoint"),
        ("no checkpoint", "", 0'i64, "", "boot-a", "oldest"),
        ("clock went back", "running", later + 5_000, "boot-a", "boot-b",
         "clamped")]:
      checkpoint name
      let (db, one, two) = freshHub(ch.client)
      if name != "first start":
        db.batch(one, Now - 5_000)
        db.batch(two, Now - 9_000)
      if previous.len > 0:
        db.writeCheckpoint(Checkpoint(atUnixMillis: previousAt,
          bootId: previousBoot, stopped: previous == "stopped"))
      let window = db.recoverDurability(bootId, later)
      if want == "none":
        check not window.found
        check db.possiblyLost() == ""
      else:
        let start =
          case want
          of "checkpoint": Now
          of "oldest": Now - 9_000
          else: later
        check window.found
        check window.fromUnixMillis == start
        check window.untilUnixMillis == later
        check db.possiblyLost() == "one\thost-one\t" & $start & "\t" &
          $later & "\ntwo\thost-two\t" & $start & "\t" & $later & "\n"
        check ("clock went back" in window.reason) == (want == "clamped")
      # This start's checkpoint: the next start under this boot records
      # nothing more.
      check db.newest() == Checkpoint(atUnixMillis: later, bootId: bootId)
      if bootId.len > 0:
        check not db.recoverDurability(bootId, later + 1).found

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

    proc serve(): (Process, string) =
      ## A started hub, and what it printed before it listened.
      let server = startProcess(hubd, args = @["serve", "--listen",
        "127.0.0.1:0", "--scratch", scratch,
        "--checkpoint-interval-millis", "1000"] & connection,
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

    proc ends(server: Process): int =
      var waited = 0
      while server.running and waited < 30_000:
        sleep(100)
        waited += 100
      if server.running:
        server.kill()
      result = server.waitForExit()
      server.close()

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
    check server.ends() == 0
    check db.newest().stopped

    (server, said) = serve()
    check "may be lost" notin said
    # Periodic checkpoints: at least two more within 10 s.
    let before = checkpoints()
    var waited = 0
    while checkpoints() < before + 2 and waited < 10_000:
      sleep(200)
      waited += 200
    check checkpoints() >= before + 2
    server.kill()
    discard server.ends()
    check db.newest().bootId == boot
    check not db.newest().stopped

    (server, said) = serve()
    check "may be lost" notin said
    check db.possiblyLost() == ""
    server.kill()
    discard server.ends()

    let lastRun = db.newest()
    db.writeCheckpoint(Checkpoint(atUnixMillis: lastRun.atUnixMillis,
      bootId: "a-boot-before-this-one"))
    (server, said) = serve()
    check "may be lost" in said
    check db.possiblyLost().startsWith("one\thost-one\t" &
      $lastRun.atUnixMillis & "\t")
    # SIGINT stops it like SIGTERM.
    check posix.kill(Pid(server.processID), SIGINT) == 0
    check server.ends() == 0
    check db.newest().stopped
