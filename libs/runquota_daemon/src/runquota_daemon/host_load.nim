## Host load, and the ceiling it puts over every admission grant.
##
## WHY A CEILING. The CPU pressure gate (``cpu_pressure``) delays grants but
## never bounds them: below the pressure floor it does not read its signal,
## and its no-starvation timer lets ``pressure-hold-grants`` requests past
## it per ``pressure-max-hold`` at any reading. On a host already running
## several times more threads than it has processors, those escapes keep
## adding leases, and every lease on the host gets slower for it. PSI
## *some* cannot draw the line either, because it saturates: it reads about
## the same at 3x load as at 6x. The one-minute load average does not
## saturate, and it is what a plain "wait while the host is busy" gate in
## front of a build step compares. A step handed to RunQuota must not be
## held less strictly than such a gate would have held it.
##
## So: while the host's one-minute load is above ``admission.load-limit`` x
## the host's online logical processors, an admission pass grants NO new
## host lease (not within the pressure floor, not on the gate's timer, not
## within a class's reservation, no reclaimed grant, no widening). The
## admission code applies it; this module reads the signal and decides
## whether it is exceeded.
##
## NO HYSTERESIS. The one-minute load is already an exponentially smoothed
## average, so it does not flap the way an instantaneous reading would. The
## ceiling holds while the load is above the limit and admits again as soon
## as it is not, which is also how a plain load gate compares it.
##
## WHAT IS READ:
##
## * LINUX: the first field of ``/proc/loadavg``
##   (https://man7.org/linux/man-pages/man5/proc_loadavg.5.html), the
##   one-minute average of running and runnable (and uninterruptible)
##   threads.
## * MACOS: the first value of ``getloadavg(3)``, the same quantity.
## * WINDOWS has no load average, so one is computed the way the Unix
##   kernels compute theirs: each sample is ``\System\Processor Queue
##   Length`` (threads ready but waiting) plus the busy logical processors
##   (``\Processor(_Total)\% Processor Time`` x logical processors / 100),
##   folded into an exponentially damped average with a 60 s time constant,
##   ``load = load x e + sample x (1 - e)``, ``e = exp(-dt / 60 s)``,
##   starting from the first sample (``dampedLoad``). ``% Processor Time``
##   is a rate counter, so the first collection only takes its baseline and
##   is reported unavailable.
##
## A FILE OVERRIDE (``runquotad --load-file PATH``) replaces the reading on
## every platform. It is read in ``/proc/loadavg``'s format: the first
## whitespace-separated field. That is how tests hold the signal where they
## need it instead of reading the shared host's load.
##
## AN UNREADABLE SIGNAL HOLDS NOTHING: no ceiling is applied, and the
## reading is reported unavailable with the reason.
##
## The limit is a multiple of the host's ONLINE LOGICAL CPUS, not of the CPU
## budget: the load counts every thread on the host, leased or not, so it
## is compared with every processor the host has.
##
## The parser, the damping and the comparison are pure; only ``read``
## touches the system.

import std/[math, strutils]

when defined(windows):
  import std/[monotimes]

when defined(macosx):
  proc getloadavg(loadavg: ptr cdouble; nelem: cint): cint
    {.importc: "getloadavg", header: "<stdlib.h>".}

const
  DefaultLoadFile* = "/proc/loadavg"
    ## The default ``--load-file``. On Linux it is read as a file; on macOS
    ## and Windows this path means the platform's own reader.
  DefaultLoadLimit* = 1.5
    ## ``admission.load-limit`` when absent: no new host lease while the
    ## one-minute load is above 1.5 x the logical processors.
  MinLoadLimit* = 0.1
  MaxLoadLimit* = 1000.0
    ## The range ``admission.load-limit`` accepts (besides ``"off"``).
  LoadLimitOff* = 0.0
    ## How ``"off"`` is kept: a limit of zero applies no ceiling.
  LoadReadIntervalMillis* = 500'i64
    ## The most often the load is read. The kernels update the one-minute
    ## average every five seconds, so reading it more often learns nothing.
  WindowsLoadTimeConstantSeconds* = 60.0
    ## The time constant of the damped average computed on Windows, the
    ## one-minute load's.

type
  HostLoadSample* = object
    ## One reading of the one-minute load.
    available*: bool
    load1*: float64
    detail*: string
      ## Why it is unavailable, when it is.

  HostLoadReader* = object
    ## Reads the load; on Windows it keeps the open PDH query and the damped
    ## average between reads.
    path*: string
      ## ``DefaultLoadFile`` for the platform's own signal, any other path
      ## for a file in ``/proc/loadavg``'s format.
    when defined(windows):
      query: int
      queueCounter: int
      busyCounter: int
      collected: bool
      averaged: bool
      average: float64
      lastNanos: int64

  HostLoadCeiling* = object
    ## The ceiling's state, for admission and inspection.
    lastSample*: HostLoadSample
    logicalProcessors*: int
      ## The online logical processors when the load was last read.
    lastReadMillis*: int64
    read*: bool
      ## At least one reading has been attempted.
    appliedInPass*: bool
      ## The admission pass now running held a grant or a widening for it.
    holding*: bool
      ## The last admission pass applied it.
    passesHeld*: uint64
      ## How many admission passes have applied it.

proc parseLoadAvg*(text: string): HostLoadSample =
  ## The first whitespace-separated field of ``/proc/loadavg``'s format
  ## (``1.23 0.80 0.40 2/345 6789``). Unavailable, with the reason, when it
  ## is missing, not a number, negative or not finite.
  let fields = text.strip().splitWhitespace()
  if fields.len == 0:
    return HostLoadSample(available: false, detail: "empty")
  var value = 0.0
  try:
    value = parseFloat(fields[0])
  except ValueError:
    return HostLoadSample(available: false,
      detail: "the load is not a number: " & fields[0])
  if value != value or value < 0.0 or value == Inf:
    return HostLoadSample(available: false,
      detail: "the load is out of range: " & fields[0])
  HostLoadSample(available: true, load1: value)

proc dampedLoad*(previous, sample, elapsedSeconds: float64): float64 =
  ## One step of the exponentially damped average the Unix kernels keep:
  ## ``previous x e + sample x (1 - e)``, ``e = exp(-dt / 60 s)``. A
  ## non-positive interval leaves the average where it was.
  if elapsedSeconds <= 0.0:
    return previous
  let e = exp(-elapsedSeconds / WindowsLoadTimeConstantSeconds)
  previous * e + sample * (1.0 - e)

proc windowsLoadSample*(queueLength, processorTimePct: float64;
                        logicalProcessors: int): float64 =
  ## One Windows sample: the threads waiting for a processor plus the busy
  ## logical processors, which together count what a Unix load counts
  ## (running plus runnable). Negative counter values count as zero, and a
  ## busy share above 100 % as 100 %.
  let busy = min(100.0, max(0.0, processorTimePct)) / 100.0 *
    float64(max(1, logicalProcessors))
  max(0.0, queueLength) + busy

proc limitLoad*(limitX: float64; logicalProcessors: int): float64 =
  ## The load the ceiling is drawn at: the multiple x the processors.
  limitX * float64(max(1, logicalProcessors))

proc ceilingExceeded*(load1, limitX: float64; logicalProcessors: int): bool =
  ## Whether the ceiling holds at this load: the limit is on (above zero)
  ## and the load is strictly above it. At the limit exactly it admits.
  limitX > LoadLimitOff and load1 > limitLoad(limitX, logicalProcessors)

proc parseLoadLimit*(raw: string; limit: var float64): bool =
  ## ``admission.load-limit``: ``"off"`` (kept as ``LoadLimitOff``) or a
  ## plain decimal from ``MinLoadLimit`` to ``MaxLoadLimit`` (``"1.5"``,
  ## ``"3"``). No sign, exponent, or text that ``parseFloat`` alone would
  ## accept (``"inf"``, ``"1e2"``): the value is written by hand, and a
  ## spelling the Nix module cannot express is not accepted here either.
  let text = raw.strip()
  if text == "off":
    limit = LoadLimitOff
    return true
  if text.len == 0 or text.len > 16:
    return false
  var dots = 0
  for i, ch in text:
    if ch == '.':
      inc dots
      if i == 0 or i == text.len - 1:
        return false
    elif ch notin Digits:
      return false
  if dots > 1:
    return false
  var value = 0.0
  try:
    value = parseFloat(text)
  except ValueError:
    return false
  if value < MinLoadLimit or value > MaxLoadLimit:
    return false
  limit = value
  true

proc loadLimitText*(limit: float64): string =
  ## The limit as status and ``config show`` print it.
  if limit <= LoadLimitOff: "off" else: $limit

proc readLoadFile(path: string): HostLoadSample =
  let text =
    try:
      readFile(path)
    except IOError, OSError:
      return HostLoadSample(available: false, detail: "cannot read " & path)
  result = parseLoadAvg(text)
  if not result.available:
    result.detail = path & ": " & result.detail

when defined(windows):
  type
    PdhCounterValueDouble {.pure.} = object
      cStatus: uint32
      reserved: uint32
      doubleValue: float64

  const
    PdhErrorSuccess = 0'i32
    PdhFmtDouble = 0x00000200'u32
    PdhFmtNoCap100 = 0x00008000'u32
    ProcessorQueueLengthCounter = "\\System\\Processor Queue Length"
    ProcessorTimeCounter = "\\Processor(_Total)\\% Processor Time"

  proc pdhOpenQueryW(dataSource: WideCString; userData: uint;
    query: ptr int): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhOpenQueryW".}
  proc pdhAddEnglishCounterW(query: int; counterPath: WideCString;
    userData: uint; counter: ptr int): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhAddEnglishCounterW".}
  proc pdhCollectQueryData(query: int): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhCollectQueryData".}
  proc pdhGetFormattedCounterValue(counter: int; format: uint32;
    counterType: ptr uint32; value: ptr PdhCounterValueDouble): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhGetFormattedCounterValue".}
  proc pdhCloseQuery(query: int): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhCloseQuery".}

proc initHostLoadReader*(path = DefaultLoadFile): HostLoadReader =
  HostLoadReader(path: path)

proc close*(reader: var HostLoadReader) =
  ## Release what the native reader holds (the Windows PDH query).
  when defined(windows):
    if reader.query != 0:
      discard pdhCloseQuery(reader.query)
    reader.query = 0
    reader.queueCounter = 0
    reader.busyCounter = 0
    reader.collected = false

proc sourceName*(reader: HostLoadReader): string =
  ## Where the load is read from, for inspection: the file, or the
  ## platform's own reader (``getloadavg``, ``pdh``).
  if reader.path != DefaultLoadFile:
    return reader.path
  when defined(macosx): "getloadavg"
  elif defined(windows): "pdh"
  else: DefaultLoadFile

proc readNative(reader: var HostLoadReader;
                logicalProcessors: int): HostLoadSample =
  when defined(macosx):
    var avg: array[3, cdouble]
    if getloadavg(addr avg[0], 1) < 1:
      return HostLoadSample(available: false, detail: "getloadavg failed")
    let load = float64(avg[0])
    if load != load or load < 0.0 or load == Inf:
      return HostLoadSample(available: false,
        detail: "getloadavg returned an out-of-range load")
    HostLoadSample(available: true, load1: load)
  elif defined(windows):
    if reader.query == 0:
      if pdhOpenQueryW(nil, 0, addr reader.query) != PdhErrorSuccess:
        reader.query = 0
        return HostLoadSample(available: false,
          detail: "PdhOpenQueryW failed")
      if pdhAddEnglishCounterW(reader.query,
          newWideCString(ProcessorQueueLengthCounter), 0,
          addr reader.queueCounter) != PdhErrorSuccess:
        reader.close()
        return HostLoadSample(available: false,
          detail: "PdhAddEnglishCounterW(" & ProcessorQueueLengthCounter &
            ") failed")
      if pdhAddEnglishCounterW(reader.query,
          newWideCString(ProcessorTimeCounter), 0,
          addr reader.busyCounter) != PdhErrorSuccess:
        reader.close()
        return HostLoadSample(available: false,
          detail: "PdhAddEnglishCounterW(" & ProcessorTimeCounter &
            ") failed")
    if pdhCollectQueryData(reader.query) != PdhErrorSuccess:
      return HostLoadSample(available: false,
        detail: "PdhCollectQueryData failed")
    if not reader.collected:
      # `% Processor Time` is a rate: the first collection is its baseline.
      reader.collected = true
      return HostLoadSample(available: false,
        detail: ProcessorTimeCounter & ": baseline taken")
    var queue, busy: PdhCounterValueDouble
    var counterType = 0'u32
    if pdhGetFormattedCounterValue(reader.queueCounter, PdhFmtDouble,
        addr counterType, addr queue) != PdhErrorSuccess:
      return HostLoadSample(available: false,
        detail: "PdhGetFormattedCounterValue(" & ProcessorQueueLengthCounter &
          ") failed")
    if pdhGetFormattedCounterValue(reader.busyCounter,
        PdhFmtDouble or PdhFmtNoCap100, addr counterType,
        addr busy) != PdhErrorSuccess:
      return HostLoadSample(available: false,
        detail: "PdhGetFormattedCounterValue(" & ProcessorTimeCounter &
          ") failed")
    let sample = windowsLoadSample(queue.doubleValue, busy.doubleValue,
      logicalProcessors)
    let now = getMonoTime().ticks
    if not reader.averaged:
      # FROM THE FIRST SAMPLE, not from zero: a daemon started on a busy
      # host must not read it as idle for its first minutes. It then
      # follows the load with the 60 s constant.
      reader.averaged = true
      reader.average = sample
    else:
      reader.average = dampedLoad(reader.average, sample,
        float64(now - reader.lastNanos) / 1.0e9)
    reader.lastNanos = now
    HostLoadSample(available: true, load1: reader.average)
  else:
    readLoadFile(DefaultLoadFile)

proc read*(reader: var HostLoadReader;
           logicalProcessors: int): HostLoadSample =
  ## One reading: the override file when one is named, else the platform's
  ## own signal. ``logicalProcessors`` is used only by the Windows sample.
  if reader.path != DefaultLoadFile:
    return readLoadFile(reader.path)
  reader.readNative(logicalProcessors)

proc due*(ceiling: HostLoadCeiling; nowMillis: int64): bool =
  ## Whether a new reading should be taken now.
  not ceiling.read or
    nowMillis - ceiling.lastReadMillis >= LoadReadIntervalMillis

proc observe*(ceiling: var HostLoadCeiling; sample: HostLoadSample;
              logicalProcessors: int; nowMillis: int64) =
  ## Record one reading. There is no state beyond the reading itself: the
  ## ceiling has no hysteresis.
  ceiling.lastSample = sample
  ceiling.logicalProcessors = max(1, logicalProcessors)
  ceiling.lastReadMillis = nowMillis
  ceiling.read = true

proc exceeded*(ceiling: HostLoadCeiling; limitX: float64): bool =
  ## The last reading is available and above ``limitX`` x the processors.
  ceiling.lastSample.available and ceilingExceeded(ceiling.lastSample.load1,
    limitX, ceiling.logicalProcessors)
