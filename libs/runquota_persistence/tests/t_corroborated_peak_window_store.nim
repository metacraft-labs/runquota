## A learned row's peak window and its record of recent finishes survive
## both of the row's encodings (since 2026-12-10).
##
## The row is stored twice: as columns of `learned_estimates` in SQLite,
## and as a line of the writer's pending queue (`encodePending`) between a
## finish and the batch that commits it. A field either one leaves out comes
## back as its default and is then written over on disk.
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## 1. SQLite: a row written synchronously (`writeEstimateNow`, which never
##    goes through the queue) reads back with its window and finishes after
##    every pooled connection is closed and the store reopened. Mutation:
##    leaving the columns out of the upsert, or out of the select.
## 2. The pending queue: a row enqueued through the real writer thread
##    reads back the same. Mutation: leaving the fields out of
##    `encodePending` / `decodePending` (case 1 stays green).
## 3. A store that predates the columns gains them, and its rows read as an
##    empty window and no recorded finishes. Mutation: bumping the schema
##    version instead (the row is not read at all).
## 4. The text forms: a malformed entry is dropped, not the row; more than
##    `PeakWindowSize` entries keep the newest. Mutation: keeping the
##    oldest.
##
## NO MOCKS: real SQLite files, the production writer thread.

import std/[os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc
from runquota_core/memory_cap import RunEnding
import runquota_persistence

const
  GiB = 1'u64 shl 30
  oldSchema = """
create table learned_estimates (
  scope text not null,
  command_stats_id text not null,
  schema_version integer not null,
  conservative_memory_bytes integer not null,
  recent_peak_memory_bytes integer not null,
  sample_count integer not null,
  last_outcome integer not null,
  updated_unix_millis integer not null,
  primary key (scope, command_stats_id, schema_version)
);
insert into learned_estimates values
  ('session:runquota run', 'git push', 1, 1250, 1000, 3, 0, 1700000000000);
"""

proc windowedRow(key: string): LearnedEstimateRow =
  LearnedEstimateRow(scope: "session:runquota run", commandStatsId: key,
    conservativeMemoryBytes: 5'u64 * GiB, recentPeakMemoryBytes: GiB,
    sampleCount: 9'u32, updatedUnixMillis: 1_800_000_000_000'u64,
    maxObservedPeakBytes: 20'u64 * GiB, taughtBy: @[1000'i64],
    peakWindow: @[GiB, 20'u64 * GiB, 4'u64 * GiB, 4'u64 * GiB],
    recentFinishes: @[
      MemoryFinish(kind: mfRanToEnd),
      MemoryFinish(kind: mfMemoryKill, peakBytes: 3'u64 * GiB,
        leaseMemoryBytes: 512'u64 shl 20),
      MemoryFinish(kind: mfStopped),
      MemoryFinish(kind: mfMemoryKill, peakBytes: 2'u64 * GiB,
        leaseMemoryBytes: 512'u64 shl 20),
      MemoryFinish(kind: mfRanToEnd)],
    peakRuns: @[
      PeakRun(peakBytes: 4'u64 * GiB, unixMillis: 1_799_999_999_000'u64,
        ending: reFailed, endingCode: 137'u32),
      PeakRun(peakBytes: 4'u64 * GiB, unixMillis: 1_800_000_000_000'u64,
        ending: reSucceeded)])

proc rowNamed(path, key: string): LearnedEstimateRow =
  for row in loadLearnedEstimates(path):
    if row.commandStatsId == key:
      return row

proc waitForRow(path, key: string): bool =
  for _ in 0 ..< 400:
    if rowNamed(path, key).commandStatsId == key:
      return true
    sleep(25)
  false

suite "the peak window in the learned-estimate store":
  test "SQLite: a synchronous write reads back after a reopen":
    let dir = createTempDir("rqcorr", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "est.sqlite"
    let store = startEstimateStore(path)
    let row = windowedRow("sync")
    check writeEstimateNow(store, row) == ""
    stopEstimateStore(store)
    closePooledConnections()
    check rowNamed(path, "sync") == row

  test "the pending queue: an enqueued row reads back the same":
    let dir = createTempDir("rqcorr", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "est.sqlite"
    let store = startEstimateStore(path)
    let row = windowedRow("queued")
    check enqueueEstimateWrite(store, row)
    check waitForRow(path, "queued")
    stopEstimateStore(store)
    closePooledConnections()
    let back = rowNamed(path, "queued")
    check back.peakWindow == row.peakWindow
    check back.recentFinishes == row.recentFinishes
    check back == row

  test "an old store's row reads as an empty window":
    let dir = createTempDir("rqcorr", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "est.sqlite"
    check runSqlScript(path, oldSchema).ok
    let loaded = loadLearnedEstimates(path)
    check loaded.len == 1
    check loaded[0].conservativeMemoryBytes == 1250'u64
    check loaded[0].peakWindow.len == 0
    check loaded[0].recentFinishes.len == 0
    check loaded[0].peakRuns.len == 0
    let columns = queryBound(path, "pragma table_info(learned_estimates)", [])
    check columns.ok
    check "|peak_window|" in columns.output
    check "|recent_finishes|" in columns.output

  test "the text forms: malformed entries dropped, the newest kept":
    check encodePeakWindow([1'u64, 2, 3]) == "1;2;3"
    check decodePeakWindow("1;x;;0;3") == @[1'u64, 3]
    var many: seq[uint64] = @[]
    for i in 1'u64 .. 12'u64:
      many.add(i)
    check decodePeakWindow(encodePeakWindow(many)) ==
      @[5'u64, 6, 7, 8, 9, 10, 11, 12]
    let finishes = windowedRow("text").recentFinishes
    check decodeRecentFinishes(encodeRecentFinishes(finishes)) == finishes
    check decodeRecentFinishes("r;q;k:1;k:5:6;s") == @[
      MemoryFinish(kind: mfRanToEnd),
      MemoryFinish(kind: mfMemoryKill, peakBytes: 5'u64,
          leaseMemoryBytes: 6'u64),
      MemoryFinish(kind: mfStopped)]
    check encodeRecentFinishes(finishes).find(',') < 0
    let runs = windowedRow("text").peakRuns
    check decodePeakRuns(encodePeakRuns(runs)) == runs
    check encodePeakRuns(runs).find(',') < 0
    # No peak, an ending that is none, a code past 32 bits, too few fields.
    check decodePeakRuns("0:1:1:0;5:1:4:0;5:1:0:0;5:1:2:4294967296;5:1:2;x;" &
      "6:7:3:11") == @[PeakRun(peakBytes: 6'u64, unixMillis: 7'u64,
        ending: reCrashed, endingCode: 11'u32)]
    var manyRuns: seq[PeakRun]
    for i in 1'u64 .. 12'u64:
      manyRuns.add(PeakRun(peakBytes: i, ending: reSucceeded))
    check decodePeakRuns(encodePeakRuns(manyRuns)) == manyRuns[4 .. ^1]
    check encodeRecentFinishes(finishes).find('|') < 0
