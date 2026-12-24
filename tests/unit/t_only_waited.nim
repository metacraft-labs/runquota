## Which finished commands only waited for work done elsewhere, and what is
## then left of their figures (`runquota_exec/waiting_client`).
##
## Mutations that must turn this red: any one of the bounds removed or moved;
## unknown CPU time read as none; a command ended by its memory cap taken for
## a waiting one; a figure left in `withoutLearnableFigures`; the key printed
## as it is.
##
## NO MOCKS: pure functions over values.

import std/[strutils, unittest]

import runquota_core
import runquota_process/types as processTypes
import runquota_exec/waiting_client

const MiB = 1'u64 shl 20

proc ended(millis, cpuMillis: uint64; peak = 6'u64 * MiB): ProcessCompletion =
  ProcessCompletion(exited: true, elapsedMillis: millis,
    peakResidentMemoryBytes: peak, memoryCapMeasured: true,
    memoryPeakBytes: peak, memoryPeakSource: mpsCgroup,
    totals: FinishTotals(known: true, cpuUserMicros: cpuMillis * 500'u64,
      cpuSysMicros: cpuMillis * 500'u64, maxRssBytes: peak,
      durationMillis: millis))

suite "a command that only waited":
  test "long, idle and small is waiting":
    check ended(874_607'u64, 108'u64).onlyWaited
    check ended(MinWaitMillis, 99'u64).onlyWaited

  test "each bound holds on its own":
    check not ended(MinWaitMillis - 1'u64, 0'u64).onlyWaited
    check not ended(MinWaitMillis, 100'u64).onlyWaited
    check ended(MinWaitMillis, 0'u64, MaxWaitingPeakBytes - 1'u64).onlyWaited
    check not ended(MinWaitMillis, 0'u64, MaxWaitingPeakBytes).onlyWaited
    # Any one of the three figures keeps a command that holds memory.
    var sampled = ended(MinWaitMillis, 0'u64)
    sampled.peakResidentMemoryBytes = MaxWaitingPeakBytes
    check not sampled.onlyWaited
    var largest = ended(MinWaitMillis, 0'u64)
    largest.totals.maxRssBytes = MaxWaitingPeakBytes
    check not largest.onlyWaited
    var tree = ended(MinWaitMillis, 0'u64)
    tree.memoryPeakBytes = MaxWaitingPeakBytes
    check not tree.onlyWaited

  test "unknown CPU time is not no CPU time":
    var completion = ended(MinWaitMillis, 0'u64)
    completion.totals = FinishTotals()
    check not completion.onlyWaited

  test "an end by memory is never a wait":
    for i in 0 .. 3:
      var completion = ended(MinWaitMillis, 0'u64)
      case i
      of 0: completion.capExceeded = true
      of 1: completion.capKilled = true
      of 2: completion.capReached = true
      else: completion.oomKilledOutsideCap = true
      checkpoint $i
      check not completion.onlyWaited

  test "nothing to learn is left, and the rest is":
    var completion = ended(20_000'u64, 40'u64)
    completion.cpuProfile = CpuProfile(intervalMillis: 100'u32, samples: @[500'u16])
    let left = completion.withoutLearnableFigures()
    check left.peakResidentMemoryBytes == 0'u64
    check left.totals.maxRssBytes == 0'u64
    check left.memoryPeakBytes == 0'u64
    check not left.memoryCapMeasured
    check left.cpuProfile == CpuProfile()
    check left.memoryProfile == MemoryProfile()
    check left.exited
    check left.elapsedMillis == 20_000'u64
    check left.totals.known
    check left.totals.cpuUserMicros == 20_000'u64

  test "the line names the remedy, on one line":
    let line = onlyWaitedLine("a\nkey", ended(874_607'u64, 108'u64))
    check "874 s, 0.1 s of CPU" in line
    check "nothing was learned for a\\x0Akey" in line
    check "'runquota run' and the same stats key" in line
    check '\n' notin line
