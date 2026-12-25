## The memory a running tree NEEDS: what its cgroup leaf holds that the
## kernel cannot take back at once.
##
## WHY NOT `memory.peak`. The leaf's peak counts the page cache its processes
## filled, so a step that only reads a large file looks as large as the file.
## WHY NOT THE RESIDENT SET. The largest single process misses a tree of many
## small ones, and a sum over the tree counts shared pages more than once.
##
##     need = anon + shmem + (kernel - slab_reclaimable) + sock
##            + file_dirty + file_writeback + unevictable
##            + memory.swap.current
##            + what `memory.stat` may not have counted yet (below)
##     and never more than memory.current + memory.swap.current
##
## from the leaf's `memory.stat`, `memory.current` and `memory.swap.current`
## (https://docs.kernel.org/admin-guide/cgroup-v2.html#memory-interface-files).
## Swapped-out memory is needed too: the tree will ask for it again. Pages that are dirty or being written out are cache, but the kernel must
## write them before it can take them back; `unevictable` holds locked ones.
##
## `memory.stat` IS LATE, `memory.current` is not. Each CPU collects changes of
## the statistics, and a read adds them up only when enough have come
## together. A command of 0.5 MB that runs for 0.4 s can read as 0 all its
## life, and one that holds 4 MiB, spread over 32 CPUs, did. So the most that
## can be missing is added (`memoryStatLag`), and the bound above keeps the
## figure at what the leaf holds. That is 16 MiB on 32 CPUs with 4 KiB pages.
## A tree that holds less than it therefore reads as all it holds, page cache
## included: SMALL FIGURES DO NOT TELL NEED FROM CACHE. A larger tree reads by
## up to that amount too much.
## A kernel whose lag has no known bound gives no figure.
##
## IT ERRS TOWARDS TOO MUCH. A locked anonymous page is in `unevictable` too,
## and a page read back from swap can still have its place there. Both count
## twice, up to the bound. Taking `swapcached` off would err the other way: a
## page only in the swap cache is not in `anon`.
##
## WHAT IT DOES NOT SEE. A spike between two readings.
##
## THE SCHEDULE. 0.1, 0.2, 0.4 and 0.8 s after the launch, then a second after
## each reading, so a short run is read at all and a long one costs one
## reading of three small files a second. The largest reading counts. It is the
## need of the RUN only when the readings cover it: no gap above
## `NeedGapMillis` from the launch to the first, between two, or from the last
## to the end. Otherwise it is a lower bound, and says so.
##
## PURE. The sampler is given its times and readings, and the parser its
## text; `cgroup_placement.readLeafNeed` reads the files.

import std/strutils

const
  EarlyNeedMillis* = [100'i64, 200, 400, 800]
    ## The first readings, counted from the launch.
  NeedIntervalMillis* = 1000'i64
    ## After those, the time from one reading to the next.
  NeedGapMillis* = 2000'i64
    ## The longest time without a reading in a run whose need is known.

  LaggingPagesPerCpu = 128'u64
    ## What one CPU can add to the lag of `memory.stat` (`memoryStatLag`).

type
  MemoryNeed* = object
    ## What a completion says about its tree's need and its leaf's peaks.
    ## Each figure has a flag of its own: a peak of 0 is not "unknown".
    known*: bool
    bytes*: uint64
      ## The largest reading. 0 unless `known`, and never 0 when `known`.
    coversRun*: bool
      ## The readings cover the whole run. Without it `bytes` is a lower
      ## bound. False unless `known`.
    readings*: uint32
    leafPeakKnown*: bool
    leafPeakBytes*: uint64
      ## The leaf's `memory.peak`, page cache included.
    leafSwapPeakKnown*: bool
    leafSwapPeakBytes*: uint64
      ## The leaf's `memory.swap.peak` (Linux 6.5).

  NeedSampler* = object
    ## The readings of one launch. Times are milliseconds since the launch.
    readings: uint32
    maxBytes: uint64
    lastGood: int64
    nextDue: int64
    gap: bool

func initNeedSampler*(): NeedSampler =
  NeedSampler(nextDue: EarlyNeedMillis[0])

func nextDueMillis*(sampler: NeedSampler): int64 = sampler.nextDue

func due*(sampler: NeedSampler; now: int64): bool = now >= sampler.nextDue

func observe*(sampler: var NeedSampler; now: int64; ok: bool; bytes: uint64) =
  ## One reading at `now`; `ok` is false when the files could not be read.
  ## A failed reading moves the schedule on and covers nothing.
  sampler.nextDue = now + NeedIntervalMillis
  for mark in EarlyNeedMillis:
    if mark > now:
      sampler.nextDue = mark
      break
  if not ok:
    return
  if now - sampler.lastGood > NeedGapMillis:
    sampler.gap = true
  sampler.lastGood = now
  inc sampler.readings
  sampler.maxBytes = max(sampler.maxBytes, bytes)

func finish*(sampler: NeedSampler; ended: int64): MemoryNeed =
  ## The need of a run that ended at `ended`.
  result.readings = sampler.readings
  if sampler.readings == 0:
    return
  result.known = true
  result.bytes = sampler.maxBytes
  result.coversRun = not sampler.gap and
    ended - sampler.lastGood <= NeedGapMillis

func cpusIn(list: string): int =
  ## How many CPUs a kernel list like `0-3,8,10-11` names; 0 when it is not
  ## one.
  for part in list.strip().split(','):
    let ends = part.split('-')
    if ends.len > 2:
      return 0
    for text in ends:
      if text.len == 0 or text.len > 6 or not text.allCharsInSet(Digits):
        return 0
    let (first, last) = (parseInt(ends[0]), parseInt(ends[^1]))
    if last < first:
      return 0
    result += last - first + 1

func memoryStatLag*(release, onlineCpus: string; pageBytes: uint64;
                    lag: var uint64): bool =
  ## The most that a read of `memory.stat` can leave out, in bytes, on the
  ## kernel `release` (`uname -r`) with the CPUs of
  ## `/sys/devices/system/cpu/online`. False, and `lag` 0, when there is no
  ## such bound or it cannot be told.
  ##
  ## From `memcg_rstat_updated` and `memcg_vmstats_needs_flush` in
  ## mm/memcontrol.c, read in 6.8, 6.12, 6.15, 6.16, 6.18.55, 7.0 and 7.2
  ## (https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/tree/mm/memcontrol.c?h=v6.18.55).
  ## A CPU keeps up to 63 pages of changes to itself and then hands them to
  ## the cgroup's counter; a read adds everything up once that counter is
  ## above 64 pages for each online CPU. Both parts can be missing at once,
  ## which is under 128 pages for each CPU. The background update every two
  ## seconds is not relied on.
  ##
  ## BEFORE 6.8 THERE IS NO BOUND: a read that meets another read's update
  ## returns the old figures at once, whatever has changed.
  ##
  ## Two cases can lag further, until the next background update. A change of
  ## slab memory is counted in whole pages, rounded down. And from 6.16 on a
  ## change in a cgroup that the tree made inside its leaf is no longer passed
  ## up once that inner cgroup is due for an update itself.
  lag = 0'u64
  let parts = release.split('.')
  if parts.len < 2:
    return false
  var minor = parts[1]
  for i, c in parts[1]:
    if c notin Digits:
      minor = parts[1][0 ..< i]
      break
  for text in [parts[0], minor]:
    if text.len == 0 or text.len > 6 or not text.allCharsInSet(Digits):
      return false
  if (parseInt(parts[0]), parseInt(minor)) < (6, 8):
    return false
  let cpus = cpusIn(onlineCpus)
  if cpus == 0 or pageBytes == 0:
    return false
  lag = LaggingPagesPerCpu * uint64(cpus) * pageBytes
  true

func parseMemoryNeed*(stat, current, swapCurrent: string; lag: uint64;
                      need: var uint64): bool =
  ## The need from the text of `memory.stat`, `memory.current` and
  ## `memory.swap.current` (`swapCurrent` "" where the kernel accounts no
  ## swap: what was swapped out is then missing from the figure, and nothing
  ## tells), and the most that `memory.stat` can leave out (`memoryStatLag`).
  ## False, and `need` 0, when a field it
  ## needs is missing or is not a number: a sum without one of its parts
  ## would be a figure nobody can tell from a true one. False also when the
  ## leaf is said to hold nothing: no running tree does.
  need = 0'u64
  var anon, shmem, sock, kernel, reclaimable = -1'i64
  var dirty, writeback, unevictable, total = -1'i64
  proc number(text: string; into: var int64): bool =
    let value = text.strip()
    if value.len == 0 or value.len > 18 or not value.allCharsInSet(Digits):
      return false
    into = parseBiggestInt(value)
    true
  for line in stat.splitLines():
    let space = line.find(' ')
    if space <= 0:
      continue
    let value = line[space + 1 .. ^1]
    let ok =
      case line[0 ..< space]
      of "anon": number(value, anon)
      of "shmem": number(value, shmem)
      of "sock": number(value, sock)
      of "kernel": number(value, kernel)
      of "slab_reclaimable": number(value, reclaimable)
      of "file_dirty": number(value, dirty)
      of "file_writeback": number(value, writeback)
      of "unevictable": number(value, unevictable)
      else: true
    if not ok:
      return false
  if anon < 0 or shmem < 0 or sock < 0 or dirty < 0 or writeback < 0 or
      unevictable < 0 or kernel < 0 or reclaimable < 0 or
      not number(current, total):
    return false
  # The two counters are flushed at slightly different instants.
  let held = max(0'i64, kernel - reclaimable)
  var swapped = 0'i64
  if swapCurrent.len > 0 and not number(swapCurrent, swapped):
    return false
  let parts = uint64(anon) + uint64(shmem) + uint64(sock) + uint64(held) +
    uint64(dirty) + uint64(writeback) + uint64(unevictable) +
    uint64(swapped)
  need = min(parts + lag, uint64(total) + uint64(swapped))
  need > 0
