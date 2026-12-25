## A command that only waited for work done elsewhere teaches nothing.
##
## `systemd-run --wait CMD` asks the service manager to start CMD and waits. CMD
## is then no descendant of the launcher, so the launcher measures the small
## client: a few MiB and almost no CPU for a step that may use many GiB. The
## same holds for a client of any build daemon. Learned as the command's size,
## that figure would admit the next run at almost nothing, and would advise its
## caller to lower a declaration that is right.
##
## What shows it is time without CPU: a command that ran at least
## `MinWaitMillis` and used less than 1% of one CPU, with a peak below
## `MaxWaitingPeakBytes`. The last bound keeps a process that holds real memory
## and sleeps, which is measured correctly.
##
## WHAT THIS MISSES: a wait shorter than `MinWaitMillis`, and a command that
## does part of its work itself. Their figures are learned as before.

import std/strutils

import runquota_core
import runquota_process/types as processTypes
import runquota_exec/memory_cap_launch

const
  MinWaitMillis* = 10_000'u64
    ## Shorter commands are not judged: a quick tool uses little CPU too.
  MaxWaitingPeakBytes* = 128'u64 * 1024'u64 * 1024'u64
    ## What `runquota run` reserves for a command it knows nothing about, so
    ## a peak below it would never have raised a reservation.

proc onlyWaited*(completion: ProcessCompletion): bool =
  ## Whether the finished command only waited for work done elsewhere (this
  ## module's header). False when its CPU time is not known, or when its
  ## memory cap was involved in its end.
  if not completion.totals.known or completion.capExceeded or
      completion.capKilled or completion.capReached or
      completion.oomKilledOutsideCap:
    return false
  let elapsed = completion.elapsedMillis
  let cpuMillis = (completion.totals.cpuUserMicros +
    completion.totals.cpuSysMicros) div 1000'u64
  let peak = max(completion.peakResidentMemoryBytes,
    max(completion.totals.maxRssBytes, completion.memoryPeakBytes))
  elapsed >= MinWaitMillis and cpuMillis < elapsed div 100'u64 and
    peak < MaxWaitingPeakBytes

proc withoutLearnableFigures*(completion: ProcessCompletion):
    ProcessCompletion =
  ## The completion with nothing a daemon would learn a command's size or
  ## width from: no peak, and no CPU or memory profile. How it ended, how long
  ## it ran and the CPU time it used stay. A daemon of any version learns
  ## nothing from a finish without a peak.
  result = completion
  result.peakResidentMemoryBytes = 0'u64
  result.totals.maxRssBytes = 0'u64
  result.memoryCapMeasured = false
  result.memoryPeakBytes = 0'u64
  result.memoryPeakSource = mpsNone
  result.memoryNeed = MemoryNeed()
  result.cpuProfile = CpuProfile()
  result.memoryProfile = MemoryProfile()

proc onlyWaitedLine*(commandStatsId: string;
                     completion: ProcessCompletion): string =
  ## The one line a launcher says about such a command.
  let cpuMillis = (completion.totals.cpuUserMicros +
    completion.totals.cpuSysMicros) div 1000'u64
  "this command only waited (" & $(completion.elapsedMillis div 1000'u64) &
    " s, " & formatFloat(float(cpuMillis) / 1000.0, ffDecimal, 1) &
    " s of CPU): its work ran in processes RunQuota did not start, such as " &
    "a service unit, so nothing was learned for " &
    printableName(commandStatsId) & ". To have it measured, start the step " &
    "inside with 'runquota run' and the same stats key."
