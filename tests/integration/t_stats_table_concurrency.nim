## The published stats table: THE CONCURRENCY MUST BE SHOWN TO HAVE HAPPENED.
##
## Every other clause in this milestone passes when the writer is idle. A
## reader whose retry loop does nothing returns the right answer, never
## blocks, never fails, and satisfies the emptied-table control — so a run
## in which the retry counter is zero is a run that tested nothing, and the
## gate says so in as many words. This file is where a REAL SECOND PROCESS
## updates entries continuously while this one reads them.
##
## Three properties, and each needs the second process for its own reason:
##
##   1. **The retry counter is non-zero, and no snapshot is torn.** Every
##      payload word of a round carries the same generation number (the
##      device `shm_lease_seqlock.tla` uses: "round k stores k into every
##      word"), so "this is some single writer round's complete payload" is a
##      checkable equality. A reader that returns five words that are not all
##      equal has torn.
##   2. **A slot rebound under a reader never yields the other key's
##      numbers.** The seqlock model's finding 8: this failure is NOT a tear. The snapshot
##      is perfectly coherent and no sequence number detects anything; what
##      it belongs to is another key's work. The two keys' payloads live in
##      disjoint numeric bands so the wrong answer is recognisable.
##   3. **Position independence by execution: different virtual bases.** The seqlock model explicitly did
##      not model cross-mapping. The writer reports the address it mapped at
##      and this test attaches at a deliberately different one with
##      `MAP_FIXED`; the assertion fails if they coincide, so a run that
##      proved nothing cannot pass quietly.
##
## NO MOCKS. A real segment on a real filesystem, a real second process, and
## the shipped reader.

import std/[os, osproc, streams, strutils, tables, times, unittest]

# `readToEnd`, not `streams.readAll`: on Windows `readAll` stops at the
# first short pipe read and returns only what the child had written so far.
from runquota_core/child_process import readToEnd

import runquota_stats_table

const driverSource = "tests/fixtures/stats-table/publish_driver.nim"

var driverBinary = ""

proc scratchDir(tag: string): string =
  result = getTempDir() / ("rq-stats-conc-" & tag & "-" & $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc parseReport(output: string): Table[string, string] =
  result = initTable[string, string]()
  for line in output.splitLines():
    let parts = line.strip().split(' ', maxsplit = 1)
    if parts.len == 2:
      result[parts[0]] = parts[1]

proc waitForReady(path: string; timeoutMs: int): bool =
  let deadline = epochTime() + float(timeoutMs) / 1000.0
  while epochTime() < deadline:
    if fileExists(path): return true
    sleep(5)
  false

# HOW LONG A CONTENDED READER READS. Both contention cases used to read for a
# fixed 1.2 s and then assert that the fixture had been real: enough coherent
# hits, at least one exhausted retry budget, both sides of the rebind. Those
# floors are anti-vacuity guards -- they say whether the run tested anything
# -- and a fixed window made them measure how much a contended host let the
# reader do in 1.2 s instead. A hosted arm64 runner let it take 894 coherent
# snapshots against 3 069 411 exhausted budgets, and the case failed with
# every property it exists for intact (torn=0). A reader starved of CPU fails
# the other way, with hits and no exhausted budget at all.
#
# So the reader now reads for at least the old window, and then until its
# fixture is real, bounded by `ReadWindowMaxSeconds`; reaching the bound fails
# the case and names what was missing. No floor was lowered and no check
# removed. The writer is told to stop through a stop file once the reader is
# done, so it writes for exactly as long as the reader reads; its own
# duration is only a bound for the case in which the stop file never comes.
const
  ReadWindowMinSeconds = 1.2
    ## The window both cases read for before, and still read for at least.
  ReadWindowMaxSeconds = 20.0
    ## How long a reader may keep reading for its fixture to become real. It
    ## bounds a wait, not the behaviour: every check is made on whatever was
    ## read, and a fixture still not real at this bound fails loudly.
  WriterBoundMillis = 30_000
    ## The writer's own bound. Above `ReadWindowMaxSeconds`, so the writer
    ## never stops before the reader does; the stop file normally ends it.
  ReaderHitFloor = 1000
    ## The retry case's anti-vacuity floor on coherent hits.

proc readWindowOpen(startedAt: float; fixtureReal: bool): bool =
  ## Whether a contended reader keeps reading: always within the minimum
  ## window, then only until the fixture is real or the bound is reached.
  let elapsed = epochTime() - startedAt
  if elapsed < ReadWindowMinSeconds: true
  elif fixtureReal: false
  else: elapsed < ReadWindowMaxSeconds

proc stopWriter(writer: Process; stopFile: string) =
  ## Ask a continuous writer started with ``stopFile`` to stop, and reap it.
  writeFile(stopFile, "stop")
  discard writer.waitForExit(15000)
  writer.close()

suite "stats_table_concurrency":

  setup:
    if driverBinary.len == 0:
      let compiler = findExe("nim")
      check compiler.len > 0
      if compiler.len > 0:
        # `addFileExt`: `--out:` without an extension gets `.exe` on
        # Windows, so checking the bare name looked for a file the compile
        # never writes.
        let outPath = getCurrentDir() / "build" / "test-bin" /
          addFileExt("stats_table_publish_driver", ExeExt)
        # THE INNER COMPILE INHERITS THIS FILE'S BUILD MODE, and it has to.
        # The writer's release fences are what the reader's acquire fence
        # pairs with, and neither is observable at -O0: removing them leaves
        # a debug build green. The driver is the WRITER, so a hardcoded
        # argument list here would leave the writer at -O0 no matter how the
        # suite was built -- which is exactly the hole the stats table's writer-fence
        # mutation fell into. It was reported red under `-d:release`, and it
        # was red the way it was run by hand; the shipped test could not
        # reach that configuration at all.
        var buildArgs = @["c", "--threads:on",
                          "--nimcache:build/nimcache/stats_table_publish_driver",
                          "--out:" & outPath]
        when defined(release):
          buildArgs.add("-d:release")
        buildArgs.add(driverSource)
        let build = execProcess(compiler, args = buildArgs,
          env = nil, options = {poStdErrToStdOut})
        if not fileExists(outPath):
          echo build
        check fileExists(outPath)
        if fileExists(outPath):
          driverBinary = outPath

  test "a reader RETRIES under a continuous writer, and never returns a torn snapshot":
    require driverBinary.len > 0
    let root = scratchDir("retry")
    defer: removeDir(root)
    let path = root / "stats-table"
    let ready = root / "ready"
    let stop = root / "stop"

    var writer = startProcess(driverBinary,
      args = ["hammer", path, "16", "hot-key", $WriterBoundMillis, ready,
              stop],
      options = {poStdErrToStdOut})
    check waitForReady(ready, 8000)

    var table = openStatsTable(path)
    check table.available
    var estimate: PublishedEstimate
    var hits = 0
    var coherent = 0
    var torn = 0
    var gaveUp = 0
    # The fixture is real once the reader has both outcomes the checks below
    # need: enough coherent hits, and at least one exhausted budget.
    let startedAt = epochTime()
    while readWindowOpen(startedAt, hits > ReaderHitFloor and gaveUp > 0):
      case table.lookupEstimate("hot-key", estimate)
      of stlHit:
        inc hits
        # EVERY WORD OF A ROUND IS THE SAME NUMBER. A snapshot that mixes
        # two rounds fails this, and nothing else in the payload could.
        if estimate.memoryBytes == estimate.recentPeakBytes and
            estimate.memoryBytes == estimate.sampleCount and
            estimate.memoryBytes == estimate.updatedUnixMillis:
          inc coherent
        else:
          inc torn
      of stlTorn:
        # THE EXHAUSTED-BUDGET PATH, which the gate names among the three
        # things a reader must survive. It is only reachable while a writer
        # is genuinely updating the slot, so this is the only place in the
        # suite it can be counted at all.
        inc gaveUp
      else:
        discard

    let readSeconds = epochTime() - startedAt
    let retries = table.retryCount
    let tornCounter = table.tornCount
    table.close()
    stopWriter(writer, stop)

    echo "  reader: hits=" & $hits & " coherent=" & $coherent &
      " torn=" & $torn & " gaveUp=" & $gaveUp & " retries=" & $retries &
      " read=" & formatFloat(readSeconds, ffDecimal, 2) & "s"

    # THE FIXTURE MUST BE REAL BEFORE THE ASSERTION MEANS ANYTHING.
    if not (hits > ReaderHitFloor and gaveUp > 0):
      checkpoint "THE FIXTURE NEVER BECAME REAL in " &
        formatFloat(readSeconds, ffDecimal, 2) &
            " s of reading: needs hits > " &
        $ReaderHitFloor & " (got " & $hits & ") and gaveUp > 0 (got " &
        $gaveUp & ")"
    check hits > ReaderHitFloor
    # THE CLAUSE THE GATE NAMES. Zero here is a run in which the writer was
    # idle and this whole file asserted nothing.
    check retries > 0'u64
    # ...and the reader really did run out of budget and fall back, rather
    # than the retry loop always winning: "exhausted retry under a torn
    # read" is a state the gate requires to be survivable, and a state
    # nothing else in the suite can reach.
    check gaveUp > 0
    check tornCounter == uint64(gaveUp)
    # ...and with the retry loop doing its job, not one snapshot tore.
    check torn == 0
    check coherent == hits

  test "a slot REBOUND under a reader never yields the other key's numbers":
    require driverBinary.len > 0
    let root = scratchDir("rebind")
    defer: removeDir(root)
    let path = root / "stats-table"
    let ready = root / "ready"
    let stop = root / "stop"

    # ONE SLOT, so every publication of `cold-key` evicts `warm-key` and
    # vice versa: the rebind hazard driven continuously rather than hoped
    # for.
    var writer = startProcess(driverBinary,
      args = ["rebind", path, "warm-key", "cold-key", $WriterBoundMillis,
              ready, stop],
      options = {poStdErrToStdOut})
    check waitForReady(ready, 8000)

    var table = openStatsTable(path)
    check table.available
    var estimate: PublishedEstimate
    var hits = 0
    var misses = 0
    var wrongKeyPayloads = 0
    var incoherent = 0
    # The fixture is real once the reader has seen both sides of the
    # alternation and retried at least once: the three floors checked below.
    let startedAt = epochTime()
    while readWindowOpen(startedAt,
        hits > 0 and misses > 0 and table.retryCount > 0'u64):
      case table.lookupEstimate("warm-key", estimate)
      of stlHit:
        inc hits
        # `cold-key`'s payloads are all >= 1_000_000 and `warm-key`'s are
        # all < 1000. A value in the wrong band is another key's
        # distribution returned as this key's -- coherent, undetected by any
        # sequence number, and an admission decision on the wrong work's
        # history.
        if estimate.memoryBytes >= 1_000_000'u64:
          inc wrongKeyPayloads
        if estimate.memoryBytes != estimate.sampleCount:
          inc incoherent
      of stlAbsent, stlTorn:
        inc misses
      of stlUnavailable:
        discard

    let readSeconds = epochTime() - startedAt
    let retries = table.retryCount
    table.close()
    stopWriter(writer, stop)

    echo "  rebind: hits=" & $hits & " misses=" & $misses &
      " wrongKey=" & $wrongKeyPayloads & " retries=" & $retries &
      " read=" & formatFloat(readSeconds, ffDecimal, 2) & "s"

    # BOTH OUTCOMES MUST HAVE HAPPENED, or the test saw only one side of the
    # alternation and the rebind was never under this reader at all.
    if not (hits > 0 and misses > 0 and retries > 0'u64):
      checkpoint "THE FIXTURE NEVER BECAME REAL in " &
        formatFloat(readSeconds, ffDecimal, 2) & " s of reading: needs " &
        "hits > 0 (got " & $hits & "), misses > 0 (got " & $misses &
        ") and retries > 0 (got " & $retries & ")"
    check hits > 0
    check misses > 0
    check retries > 0'u64
    check wrongKeyPayloads == 0
    check incoherent == 0

  test "position independence: publisher and reader at DIFFERENT virtual bases, coherent either way":
    require driverBinary.len > 0
    let root = scratchDir("bases")
    defer: removeDir(root)
    let path = root / "stats-table"
    let ready = root / "ready"

    # `hold` rather than `hammer`: this test's subject is the MAPPING, and
    # under a continuous writer a reader spends nearly every attempt
    # retrying, so the run would measure the retry budget instead. The
    # contention property is asserted in the test above, which has its own
    # writer for it.
    var writer = startProcess(driverBinary,
      args = ["hold", path, "16", "mapped-key", "6000", ready],
      options = {poStdErrToStdOut})
    check waitForReady(ready, 8000)

    let writerBase = uint(parseHexInt(readFile(ready).strip()))
    # The child chooses a base and keeps an alternate mapping if that
    # address happens to coincide with the publisher's.
    let readerOut = execProcess(driverBinary,
      args = ["read-at", path, "mapped-key", "20000", $(64 * 1024 * 1024),
              toHex(writerBase, 16)],
      env = nil, options = {poStdErrToStdOut})
    let readerReport = parseReport(readerOut)
    require readerReport.hasKey("base")
    let readerBase = uint(parseHexInt(readerReport["base"]))

    # Three simultaneous local mappings have three distinct bases. At most
    # two can coincide with the other processes, so one must differ from
    # both. This establishes the fixture even with ASLR disabled.
    var views: array[3, StatsTable]
    defer:
      for view in views.mitems: view.close()
    var selected = -1
    for i in 0 ..< views.len:
      views[i] = openStatsTable(path)
      require views[i].available
      let base = cast[uint](views[i].unsafeMappedBase())
      if base != writerBase and base != readerBase:
        selected = i
        break
    require selected >= 0
    let table = addr views[selected]
    var estimate: PublishedEstimate
    var localHits = 0
    var localCoherent = 0
    for _ in 0 ..< 20000:
      if table[].lookupEstimate("mapped-key", estimate) == stlHit:
        inc localHits
        if estimate.memoryBytes == estimate.sampleCount and
            estimate.memoryBytes == estimate.updatedUnixMillis:
          inc localCoherent
    let localBase = cast[uint](table[].unsafeMappedBase())

    let writerOutput = writer.outputStream.readToEnd()
    discard writer.waitForExit(15000)
    writer.close()

    let writerReport = parseReport(writerOutput)
    echo "  bases: writer=" & writerReport.getOrDefault("base") &
      " reader=" & readerReport.getOrDefault("base") &
      " local=" & toHex(localBase, 16)

    require writerReport.hasKey("base")
    check uint(parseHexInt(writerReport["base"])) == writerBase
    check writerBase != readerBase
    check writerBase != localBase
    check readerBase != localBase

    # Every process read coherent entries from its own base.
    check readerReport.hasKey("hits")
    check parseInt(readerReport["hits"]) > 1000
    check parseInt(readerReport["coherent"]) == parseInt(readerReport["hits"])
    check localHits > 1000
    check localCoherent == localHits
