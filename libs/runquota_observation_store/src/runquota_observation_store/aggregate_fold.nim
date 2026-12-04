## The published aggregate, kept as a FOLD instead of recomputed from the
## store at every publication.
##
## The published table is a cache of what the socket answers for a key,
## never a second source of truth (the observation store's query interface:
## anything the table can answer, the socket answers too, and with the same
## figures). This module is how the daemon keeps it so without re-reading
## a key's history at every publication.
##
## WHY. The shared-memory table carries, per stats key, two figures for the
## daemon's own hardware profile: how many execution rows there are and
## the largest ``peak_rss_bytes`` among them. The publisher used to get them
## from ``estimateFor``, the socket's read, which fetches EVERY row of the
## key, parses it and sorts the durations. A finish dirties its key, so each
## publication cost time proportional to the key's history, without bound
## until retention removed rows. That made capture's cost grow with every
## build: with 64 single-key launches per round, the capturing daemon's
## extra CPU per round grew roughly fivefold over 24 rounds, and the
## publisher was 11% of that daemon's CPU after about 1000 rows.
##
## WHAT. One fold per key: ``(count, maxPeak)``. It is SEEDED from the store
## once, by one aggregate query, the first time its key is published, and
## from then on it is updated by the observation writer from each execution
## row it has COMMITTED (``noteCommittedLocked``). Both are a count and a
## maximum, so the incremental update is exact: the fold always holds what
## ``estimateFor`` would answer for ``sampleCount`` and ``peakRssBytesMax``
## over the same rows.
##
## WHY ONE LOCK COVERS THE COMMIT AND THE SEED. A row must be counted once.
## If the seed's query could run between a batch's commit and the fold
## updates for that batch, the seed would already see the rows and the
## updates would count them again; if a commit could land between the seed's
## query and its insert, the fold would miss them. So the writer holds
## ``foldLock`` across "commit the batch, then fold its rows", and a seed
## holds it across "query, then insert". Nothing else writes executions to a
## live store (the daemon is its only writer); the two other things that
## change its rows, a retention pass and a merge, call
## ``discardAggregateFolds`` after EVERY attempt, so a seed taken before
## their change is thrown away and the next publication seeds again. The
## folds are also tied to one store file, by path and file identity, so a
## store replaced under the daemon is read afresh rather than added to.
##
## WHY THE MEMORY IS THE C ALLOCATOR'S. The folds are written by the
## writer's thread and read by the publisher's, and either may outlive the
## other (tests start and stop the writer many times in one process). Under
## ORC a Nim allocation belongs to the region of the thread that made it,
## and freeing it after that thread has gone crashes inside the allocator;
## ``runquota_core/process_owned`` explains this at length. Keys therefore
## live in an ``OwnedStrings`` and the figures in an array from ``malloc``.
##
## BOUNDED. At most ``MaxFolds`` keys. Past that the least recently used
## fold is dropped; if its key is published again it is seeded again, which
## costs one aggregate query and changes no figure.
##
## Module-level state is plain data behind one lock, with no ``ref`` and no
## Nim-heap value shared between threads.

import std/[atomics, hashes, locks, os, strutils]

import ./sqlite_cli
import runquota_core/process_owned

const
  MaxFolds* = 4096
    ## Sixteen times the published table's default slot count
    ## (``runquota_stats_table`` ``DefaultStatsSlotCount``): enough that a
    ## key resident in the table keeps its fold, small enough (a few
    ## hundred KiB with the keys) that the bound is never a cost.

type
  FoldFigures = object
    keyHash: Hash
    count: int64
    maxPeak: int64
    lastUse: int64

  FoldAnswer* = object
    ## What the publisher publishes for one key.
    ok*: bool
      ## False when the seed's query failed (the store cannot be read). The
      ## publisher then publishes "unknown", as it did when ``estimateFor``
      ## answered nothing, and nothing is cached, so the next publication
      ## tries again.
    count*: int64
    maxPeak*: int64

  FoldRecord* = object
    ## One committed execution row, as far as the fold is concerned.
    statsKey*: string
    profile*: string
      ## ``foldProfileKey(host_id, hardware_id)``: a profile is a host AND a
      ## hardware identity, since identical machines share the latter.
    peakRssBytes*: int64

proc foldProfileKey*(hostId, hardwareId: string): string =
  ## The profile key the fold is for. A host id never holds a NUL.
  hostId & "\0" & hardwareId

proc cMalloc(size: csize_t): pointer {.importc: "malloc",
  header: "<stdlib.h>".}
proc cFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}

var
  foldLock: Lock
  foldKeys: OwnedStrings
    ## Index-aligned with ``foldFigures``.
  foldFigures: ptr UncheckedArray[FoldFigures]
  foldProfile: OwnedStrings
    ## Zero or one entry: the hardware profile every fold is for. A
    ## publication for another profile discards them all (the daemon's
    ## profile is fixed for its lifetime, so this happens only in tests).
  foldStorePath: OwnedStrings
  foldStoreIdentity: OwnedStrings
    ## Zero or one entry each: the store every fold was read from, by path
    ## and by file identity (device and file number). A publication for
    ## another path, or for the same path naming another file (a store
    ## deleted or replaced under the daemon, which the writer's pooled
    ## connection then reopens), discards them all: their rows are not in
    ## the store any more. The writer folds a committed row only into folds
    ## of the store it committed to.
  foldClock = 0'i64
    ## A use counter for least-recently-used eviction; not a time.
  foldSeeds: Atomic[int64]
  foldSeedFailures: Atomic[int64]
  foldDiscards: Atomic[int64]
    ## ATOMICS, NOT UNDER ``foldLock``: the daemon reads them for the
    ## ``observations`` inspection subject while it holds its own
    ## daemon-wide lock, and the writer can hold ``foldLock`` across a
    ## commit that waits up to SQLite's busy timeout behind a retention
    ## pass. Reading a counter must never put every client behind that.

initLock(foldLock)

proc acquireFoldLock*() =
  ## Taken by the observation writer around "commit a batch, then fold its
  ## rows" (see the module header for why one lock covers both).
  {.cast(gcsafe).}:
    acquire(foldLock)

proc releaseFoldLock*() =
  {.cast(gcsafe).}:
    release(foldLock)

proc ensureFigures(): bool =
  ## False when the allocator refused; the caller then folds nothing and
  ## answers from the store, which is slower and changes no figure.
  if foldFigures == nil:
    foldFigures = cast[ptr UncheckedArray[FoldFigures]](
      cMalloc(csize_t(MaxFolds * sizeof(FoldFigures))))
  foldFigures != nil

proc clearLocked() =
  foldKeys.clear()
  foldProfile.clear()
  foldStorePath.clear()
  foldStoreIdentity.clear()
  if foldFigures != nil:
    cFree(foldFigures)
    foldFigures = nil

proc findLocked(statsKey: string; keyHash: Hash): int =
  for i in 0 ..< foldKeys.len:
    if foldFigures[i].keyHash == keyHash and foldKeys.equalsAt(i, statsKey):
      return i
  -1

proc profileMatchesLocked(profileId: string): bool =
  foldProfile.len == 1 and foldProfile.equalsAt(0, profileId)

proc storeIdentity(path: string; identity: var string): bool =
  ## The store file's identity, or false when it cannot be read (it does
  ## not exist, or is not reachable). ``getFileInfo`` reads the device and
  ## file number on POSIX and the volume serial and file index on Windows.
  ## On POSIX the connection pool (``runquota_core/sqlite_inproc``) reopens
  ## a replaced store by the same identity; it checks none on Windows.
  ##
  ## ITS LIMIT. A file renamed over the store always has a new number, but
  ## a store deleted and then created afresh may be given its
  ## predecessor's number and is then taken for it. Holding the file open
  ## would pin the number, and is not done: on POSIX, closing any
  ## descriptor of a file drops every lock the process holds on it,
  ## SQLite's included (https://www.sqlite.org/howtocorrupt.html § 2.2).
  try:
    let info = getFileInfo(path)
    identity = $info.id.device & ":" & $info.id.file
    true
  except OSError:
    false

proc storeMatchesLocked(path, identity: string): bool =
  foldStorePath.len == 1 and foldStorePath.equalsAt(0, path) and
    foldStoreIdentity.len == 1 and foldStoreIdentity.equalsAt(0, identity)

proc evictOldestLocked() =
  var oldest = 0
  for i in 1 ..< foldKeys.len:
    if foldFigures[i].lastUse < foldFigures[oldest].lastUse:
      oldest = i
  foldKeys.removeAt(oldest)
  for i in oldest ..< foldKeys.len:
    foldFigures[i] = foldFigures[i + 1]

proc seedQuery(path, statsKey, profile: string;
               count, maxPeak: var int64): bool =
  ## THE SAME ROWS ``estimateFor`` READS for one profile: this key, this
  ## host and this hardware (``hardware_id = ?`` excludes NULL, as
  ## ``estimateFor``'s ``is not null`` does). Its maximum starts at 0 there,
  ## so a store whose largest peak were negative would answer 0; ``max``
  ## below does the same.
  let split = profile.find('\0')
  if split < 0:
    return false
  let outcome = querySqlite(path,
    "select count(*) || '|' || coalesce(max(peak_rss_bytes), 0)" &
      " from executions where command_stats_id = ?" &
      " and host_id = ? and hardware_id = ?;",
    [sqlText(statsKey), sqlText(profile[0 ..< split]),
     sqlText(profile[split + 1 .. ^1])])
  if not outcome.ok:
    return false
  let fields = outcome.output.strip().split('|')
  if fields.len != 2:
    return false
  try:
    count = parseBiggestInt(fields[0])
    maxPeak = max(0'i64, parseBiggestInt(fields[1]))
  except ValueError:
    return false
  true

proc foldedAggregate*(path, statsKey, hostId, hardwareId: string): FoldAnswer =
  ## The figures to publish for ``statsKey`` on this host and hardware:
  ## from the fold when there is one, else seeded from the store at
  ## ``path`` now.
  ##
  ## The caller must have flushed the observation writer first if it wants
  ## the rows queued before this call included (the publisher does).
  let profileId = foldProfileKey(hostId, hardwareId)
  {.cast(gcsafe).}:
    acquire(foldLock)
    try:
      var identity = ""
      let identified = storeIdentity(path, identity)
      if not identified or not profileMatchesLocked(profileId) or
          not storeMatchesLocked(path, identity):
        clearLocked()
        if identified:
          discard foldProfile.add(profileId)
          discard foldStorePath.add(path)
          discard foldStoreIdentity.add(identity)
      # A store whose identity cannot be read is answered from the store and
      # nothing is cached for it.
      let cached = identified and foldProfile.len == 1 and
        foldStorePath.len == 1 and foldStoreIdentity.len == 1 and
        ensureFigures()
      inc foldClock
      let keyHash = hash(statsKey)
      let found = if cached: findLocked(statsKey, keyHash) else: -1
      if found >= 0:
        foldFigures[found].lastUse = foldClock
        return FoldAnswer(ok: true, count: foldFigures[found].count,
          maxPeak: foldFigures[found].maxPeak)
      var count, maxPeak: int64
      if not seedQuery(path, statsKey, profileId, count, maxPeak):
        discard foldSeedFailures.fetchAdd(1, moRelaxed)
        return FoldAnswer(ok: false)
      discard foldSeeds.fetchAdd(1, moRelaxed)
      if not cached:
        return FoldAnswer(ok: true, count: count, maxPeak: maxPeak)
      if foldKeys.len >= MaxFolds:
        evictOldestLocked()
      if not foldKeys.add(statsKey):
        # The allocator refused: answer from the seed and cache nothing.
        return FoldAnswer(ok: true, count: count, maxPeak: maxPeak)
      foldFigures[foldKeys.len - 1] = FoldFigures(keyHash: keyHash,
        count: count, maxPeak: maxPeak, lastUse: foldClock)
      FoldAnswer(ok: true, count: count, maxPeak: maxPeak)
    finally:
      release(foldLock)

proc noteCommittedLocked*(path: string; records: openArray[FoldRecord]) =
  ## Fold the rows of a batch that has just COMMITTED to the store at
  ## ``path``. The caller holds ``foldLock`` (``acquireFoldLock``) and took
  ## it before the commit.
  ##
  ## A key with no fold is skipped: its seed, whenever it happens, reads
  ## these rows from the store. A row for another profile is skipped too,
  ## since no fold is for it, and so is a batch for another store.
  if foldFigures == nil or foldProfile.len != 1 or
      foldStorePath.len != 1 or not foldStorePath.equalsAt(0, path):
    return
  for record in records:
    if not foldProfile.equalsAt(0, record.profile):
      continue
    let found = findLocked(record.statsKey, hash(record.statsKey))
    if found < 0:
      continue
    inc foldFigures[found].count
    if record.peakRssBytes > foldFigures[found].maxPeak:
      foldFigures[found].maxPeak = record.peakRssBytes

proc discardAggregateFolds*() =
  ## Every fold is forgotten; the next publication of each key seeds it
  ## from the store again. Called AFTER a change to the store's executions
  ## that did not come through the writer (a retention pass that removed
  ## rows, a merge that added some) has committed.
  {.cast(gcsafe).}:
    acquire(foldLock)
    try:
      clearLocked()
      discard foldDiscards.fetchAdd(1, moRelaxed)
    finally:
      release(foldLock)

proc aggregateFoldSeeds*(): int64 =
  ## How many times a fold was read from the store. One per key per
  ## daemon (and per discard); NOT one per publication, which is the
  ## property the fold exists for. Takes no lock (see ``foldSeeds``).
  foldSeeds.load(moRelaxed)

proc aggregateFoldSeedFailures*(): int64 =
  foldSeedFailures.load(moRelaxed)

proc aggregateFoldDiscards*(): int64 =
  foldDiscards.load(moRelaxed)

proc aggregateFoldCount*(): int =
  ## Keys with a fold now (for the bound's test).
  {.cast(gcsafe).}:
    acquire(foldLock)
    try: foldKeys.len
    finally: release(foldLock)

# ---------------------------------------------------------------------------
# The writer's side record: one per queued execution row, in process-owned
# bytes beside the row's statement. Length-prefixed, because a stats key is
# opaque and may contain any byte.
# ---------------------------------------------------------------------------

proc encodeFoldRecord*(record: FoldRecord): string =
  result = newStringOfCap(24 + record.profile.len + record.statsKey.len)
  var peak = record.peakRssBytes
  var profileLen = int64(record.profile.len)
  result.setLen(16)
  copyMem(addr result[0], addr peak, 8)
  copyMem(addr result[8], addr profileLen, 8)
  result.add(record.profile)
  result.add(record.statsKey)

proc decodeFoldRecord*(bytes: string; record: var FoldRecord): bool =
  if bytes.len < 16:
    return false
  var peak, profileLen: int64
  copyMem(addr peak, unsafeAddr bytes[0], 8)
  copyMem(addr profileLen, unsafeAddr bytes[8], 8)
  if profileLen < 0 or 16 + profileLen > int64(bytes.len):
    return false
  record.peakRssBytes = peak
  record.profile = bytes[16 ..< 16 + int(profileLen)]
  record.statsKey = bytes[16 + int(profileLen) .. ^1]
  true
