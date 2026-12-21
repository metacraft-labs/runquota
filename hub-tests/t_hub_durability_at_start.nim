## What a start records about what the previous run may have lost: the
## hub's `recoverDurability`, case by case. The durability record itself,
## and the binary that keeps it, are `t_hub_durability`'s; read its header
## first.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * The store's first start records nothing; a clean stop nothing; the
##   same boot nothing; another boot, or a boot id that cannot be read (at
##   either end), a window from the checkpoint to this start; no checkpoint
##   beside recorded batches a window from the OLDEST batch; a clock that
##   went back gives a window clamped to this start, saying so. Mutations:
##   the boot ids not compared; two unreadable boot ids taken as the same
##   boot; the stop not honoured; the no-checkpoint case dropped (a lost
##   checkpoint would be silent); the window not recorded; no checkpoint at
##   start; no clamp.
## * The window is one `possibly-lost` row per registered host, with its
##   end; the next start under the same boot records nothing more.
##
## A FILE OF ITS OWN, SO THAT IT HAS THE RUNNER'S PER-FILE BOUND (600 s)
## TO ITSELF. Each of the eight cases makes a fleet store and writes up to
## three checkpoints, and every checkpoint is a `sync()` of the WHOLE host
## (`writeCheckpoint`; a start syncs twice, `recoverDurability`): 34
## host-wide syncs in all. Their cost is the host's, not the hub's: a sync
## waits for every other tenant's dirty pages too. Measured on a shared
## 32-thread Linux CI host on 2026-12-21: this case alone took 26 s to 39 s
## at load average 20-30. As a case of `t_hub_durability` it shared the
## bound with the other durability cases, and a full hub suite at load
## average 38-55 on 32 threads ran that file past it during this case
## (2026-12-18); that is what this file fixes. It does not make the case
## fit a host where one sync takes minutes: while another process kept 512
## MiB of dirty pages in flight, a bare `sync` took 140 s to 236 s and
## this file had not finished after 650 s. The cases stay in one test,
## serially, because each needs a store of its own and a start of its own;
## splitting them further would not make a sync cheaper.
##
## NO MOCKS: a real ClickHouse server. A reboot cannot be made in a test,
## so the reboot cases insert the checkpoint as the previous boot would
## have left it, with another boot id: the boot id is the hub's one input
## about the host restarting.

import std/[strutils, unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import support/[clickhouse_fixture, durability_fixture, hub_fixture]

suite "what a start records":
  var ch: ClickHouseFixture
  setup:
    ch = startClickHouse()
  teardown:
    closePooledConnections()
    ch.stop()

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
