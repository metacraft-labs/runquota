## What a power loss may have cost, and the record of it (Fleet-Store
## § Schema, "Durability is relaxed"; D2; FS-4).
##
## THE LOSS. ClickHouse does not fsync its parts, so a batch the hub
## acknowledged is in the operating system's page cache until the kernel
## writes it back. A crash of ClickHouse or of the hub loses nothing that
## returned; a power loss or a kernel crash can lose the last seconds of
## acknowledged batches, and the hosts will not resend them. That is
## accepted, but it must not be silent.
##
## THE CHECKPOINT. Once a minute (`checkpointIntervalMillis` by default)
## the hub takes the time T, calls `sync()`, and only then inserts a row
## (T, the host's boot id, `running`) into `hub_checkpoints`
## (`writeCheckpoint`). Linux's `sync()` returns once every dirty page is
## written (sync(2), "NOTES"), and every batch acknowledged before T had
## returned before T (one writer: nothing runs between taking T and the
## sync), so all of them are on disk. A row that survives a power loss
## was inserted after its sync returned, so it proves that sync. When the
## hub is stopped it writes a last row marked `stopped` and exits; nothing
## is acknowledged after it.
##
## The checkpoint lives in ClickHouse, beside the data it vouches for,
## rather than in a file of the hub's own: a lost or volatile scratch
## directory then changes nothing. Only the newest row matters, newest by
## its `sequence` (one more than the store's highest), never by its time:
## a clock that went back across a restart must not make an older row look
## newer. `ReplacingMergeTree(sequence)` keeps one row once parts merge.
##
## AT START (`recoverDurability`), before the hub serves, the newest
## checkpoint says what the previous run may have lost:
##
## * `stopped`: nothing; the hub stopped cleanly, and the host's own
##   shutdown syncs.
## * `running` under the SAME boot id: the hub ended without stopping (a
##   crash, a kill), but the host did not restart, so the page cache was
##   never lost: nothing.
## * `running` under ANOTHER boot id, or with a boot id unreadable at
##   either end: the host restarted while the hub ran. Batches acknowledged
##   from T on may be lost.
## * NO checkpoint while `ingest_batches` holds rows (a store written
##   before checkpoints existed, or whose checkpoints were lost): nothing
##   proves any sync, so the window starts at the OLDEST recorded batch.
##   Starting at the newest would be wrong: the page cache does not write
##   in order, so a later batch's rows can survive an earlier one's loss.
##   With no rows at all it is the store's first start: nothing.
##
## THE RECORD. A window is recorded in `ingest_batches` as one row per
## registered host, outcome `possibly-lost`, `received_at_unix_millis` its
## start and `lost_until_unix_millis` its end (this start), so the health
## dashboard shows it per host. Its end is where the hub knew it stood
## again, later than the loss itself. If the wall clock went back across
## the restart, the start is clamped to the end and the detail says so.
## The rows are written, then a checkpoint; a crash between the two
## records the window again at the next start, never loses it. The rows
## carry no bytes and format 0, so neither admission rule can count them.
##
## MERGES. ClickHouse does not fsync a merged part either, and keeps the
## parts it merged for `old_parts_lifetime` (480 s by default) so that a
## crash before write-back loses nothing. The interval is therefore capped
## at 300 s (`maxCheckpointIntervalMillis`): a merge's result is synced by
## a checkpoint before its sources are removed.
##
## NOT REPORTED: `sync()` returns no error, so a write-back failure (a
## failing disk) is not seen here; the disk's own health is the SMART
## collector's (§ Deployment).

import std/[posix, strutils]

import ./clickhouse
import ./registry
import ./rowbinary

const
  checkpointIntervalMillis* = 60_000'i64
  maxCheckpointIntervalMillis* = 300_000'i64
    ## Below ClickHouse's default `old_parts_lifetime` (480 s): MERGES.
  possiblyLostOutcome* = "possibly-lost"
  bootIdPath = "/proc/sys/kernel/random/boot_id"
  checkpointColumns = ["slot", "sequence", "at_unix_millis", "boot_id",
    "stopped"]

type
  DurabilityError* = object of CatchableError

  Checkpoint* = object
    atUnixMillis*: int64
    bootId*: string
      ## The host's boot id when it was written; "" when unreadable.
    stopped*: bool

  LostWindow* = object
    found*: bool
    fromUnixMillis*, untilUnixMillis*: int64
    reason*: string

proc currentBootId*(): string =
  ## This boot's id (Linux's `/proc/sys/kernel/random/boot_id`, random at
  ## every boot), or "" where it cannot be read, which no start matches.
  try:
    readFile(bootIdPath).strip()
  except IOError, OSError:
    ""

proc writeCheckpoint*(ch: ClickHouse; checkpoint: Checkpoint) =
  ## `sync()`, then `checkpoint` inserted. `checkpoint.atUnixMillis` must
  ## be taken before the call, with no batch acknowledged in between: the
  ## `sync()` is what makes every batch acknowledged before it durable.
  ## Raises ClickHouse's errors.
  sync()
  let highest = ch.execute("SELECT max(sequence) FROM hub_checkpoints " &
    "FORMAT TSV").strip()
  var sequence: int64
  try:
    sequence = parseBiggestInt(highest) + 1
  except ValueError:
    raise newException(DurabilityError, "unreadable hub_checkpoints sequence")
  var w: RowBinaryWriter
  w.putInt64(0)
  w.putInt64(sequence)
  w.putInt64(checkpoint.atUnixMillis)
  w.putString(checkpoint.bootId)
  w.putInt64(if checkpoint.stopped: 1 else: 0)
  ch.insertRowBinary("hub_checkpoints", checkpointColumns, w.buf)

proc readCheckpoint*(ch: ClickHouse; checkpoint: var Checkpoint): bool =
  ## Whether `hub_checkpoints` holds a row, and the newest one.
  let answer = ch.execute("SELECT at_unix_millis, boot_id, stopped FROM " &
    "hub_checkpoints ORDER BY sequence DESC LIMIT 1 " &
    "FORMAT TSV")
  if answer.strip().len == 0:
    return false
  let fields = answer.strip(leading = false, chars = {'\n'}).split('\t')
  if fields.len != 3:
    raise newException(DurabilityError, "unreadable hub_checkpoints row")
  try:
    checkpoint.atUnixMillis = parseBiggestInt(fields[0])
    checkpoint.stopped = parseBiggestInt(fields[2]) != 0
  except ValueError:
    raise newException(DurabilityError, "unreadable hub_checkpoints row")
  # Boot ids are a UUID's text: nothing TSV escapes.
  checkpoint.bootId = fields[1]
  true

proc oldestBatch(ch: ClickHouse): (bool, int64) =
  ## Whether `ingest_batches` holds any row, and the oldest one's time.
  let answer = ch.execute("SELECT count(), min(received_at_unix_millis) " &
    "FROM ingest_batches FORMAT TSV").strip().split('\t')
  if answer.len != 2:
    raise newException(DurabilityError, "unreadable ingest_batches figures")
  try:
    (parseBiggestInt(answer[0]) > 0, parseBiggestInt(answer[1]))
  except ValueError:
    raise newException(DurabilityError, "unreadable ingest_batches figures")

proc lostWindow*(ch: ClickHouse; bootId: string;
                 nowUnixMillis: int64): LostWindow =
  ## What the previous run may have lost: the module header's four cases.
  var previous: Checkpoint
  if ch.readCheckpoint(previous):
    if previous.stopped:
      return LostWindow()
    if bootId.len > 0 and previous.bootId == bootId:
      return LostWindow()
    result = LostWindow(found: true, fromUnixMillis: previous.atUnixMillis,
      untilUnixMillis: nowUnixMillis,
      reason: "the host restarted while the hub ran")
  else:
    let (any, oldest) = ch.oldestBatch()
    if not any:
      return LostWindow()
    result = LostWindow(found: true, fromUnixMillis: oldest,
      untilUnixMillis: nowUnixMillis,
      reason: "no checkpoint proves any batch durable")
  if result.fromUnixMillis > result.untilUnixMillis:
    result.reason.add(" (the clock went back " &
      $(result.fromUnixMillis - result.untilUnixMillis) &
      " ms across the restart; the checkpoint read " &
      $result.fromUnixMillis & ")")
    result.fromUnixMillis = result.untilUnixMillis

proc recordLostWindow*(ch: ClickHouse; window: LostWindow) =
  ## One `possibly-lost` row per registered host.
  for host in ch.loadRegistry().hosts:
    ch.recordBatch(IngestBatch(fleetName: host.fleetName,
      hostId: host.hostId, receivedAtUnixMillis: window.fromUnixMillis,
      outcome: possiblyLostOutcome, detail: "batches acknowledged in " &
        "this window may be lost: " & window.reason,
      lostUntilUnixMillis: window.untilUnixMillis))

proc recoverDurability*(ch: ClickHouse; bootId: string;
                        nowUnixMillis: int64): LostWindow =
  ## At start, before serving: the previous run's window recorded, if it
  ## has one, then this run's first checkpoint written. Raises
  ## `DurabilityError` or ClickHouse's errors; the hub does not serve then.
  result = ch.lostWindow(bootId, nowUnixMillis)
  if result.found:
    ch.recordLostWindow(result)
  ch.writeCheckpoint(Checkpoint(atUnixMillis: nowUnixMillis, bootId: bootId))
  # This one checkpoint is synced AFTER its insert too. Were it lost while
  # the previous run's `stopped` row survived, the next start would read
  # that row and record nothing, though this run's batches were lost. A
  # later `running` row lost in steady state only leaves an earlier
  # `running` one newest, which records a longer window: safe.
  sync()
