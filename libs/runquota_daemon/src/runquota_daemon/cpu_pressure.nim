## Host CPU pressure, and the gate it drives in admission.
##
## WHAT THE SIGNAL IS. On Linux, the *some* ``avg10`` of
## ``/proc/pressure/cpu``: the share of the last ten seconds in which at
## least one runnable task waited for a CPU, in percent
## (https://docs.kernel.org/accounting/psi.html). It measures what a
## prediction can only guess: whether the work on the host already wants
## more CPU than it has. The daemon may read another file of the same
## format instead (``runquotad --cpu-pressure-file``), which is how tests
## hold the signal where they need it.
##
## WHAT THE GATE DOES. Admission uses the signal to stop adding load to a
## host whose processors are already queued for: admitting RECLAIMED work
## (into CPU predicted free), WIDENING resizable leases, and (since the
## 2026-12-01 amendment) granting declared widths once RunQuota's leases
## hold the pressure floor, each held request going past it on a timer. A
## used processor is used whoever uses it, so RunQuota's own load counts
## (operator, 2026-12-02). The gate is a
## hysteresis, so a reading hovering at one threshold does not flap the
## decision on every pass:
##
## * it CLOSES when the reading is above ``high``;
## * it OPENS when the reading is below ``low``;
## * in between, it keeps its state; it starts open.
##
## A signal that cannot be read leaves the gate's state alone and is
## reported as unavailable; what admission does then is its decision (no
## reclaimed grants, since a wrong prediction would go uncorrected, and
## widening as if there were no gate).
##
## MACOS AND WINDOWS. There is no ``/proc/pressure/cpu`` there. A file named
## with ``--cpu-pressure-file`` is read on every platform (the parse is pure,
## portable text; it is how tests hold the signal). With no such override the
## macOS reader derives a run-queue length from ``getloadavg(3)`` (below),
## while WINDOWS reads the Performance Data Helper counter ``\System\Processor
## Queue Length`` -- the threads ready to run but waiting for a processor, the
## signal Task Manager reads for CPU contention. That count is normalized to
## the gate's 0..100 scale (``WindowsQueuePressureScale``) so a value in the
## same units reaches the same gate, as does the macOS run-queue reading:
## nothing above the reader changes by platform. The Windows reading is an
## APPROXIMATION of PSI, not the same measurement -- it is an instantaneous
## queue sample, where PSI's ``avg10`` is a ten-second time average -- so it
## is noisier and carries no history; the gate's hysteresis and its read
## cadence stand in for the averaging.
##
## The macOS reading is the 1-minute load average from ``getloadavg(3)``
## (the kernel's own exponentially averaged count of threads running or
## ready to run, sampled every five seconds: macOS has no cheaper
## per-instant run-queue figure that needs no entitlement). The load counts
## the threads that are RUNNING as well as the ones waiting, so the waiting
## part -- the run queue proper -- is estimated as ``load - logicalProcessors``
## (floored at 0): a host running exactly as many threads as it has cores has
## an empty queue. That queue length is normalized exactly as Windows'
## (``QueuePressureScale``, seventy units per waiting thread per logical
## processor), so the shared defaults mean about the same load on both as
## PSI's do on Linux.
## It is an APPROXIMATION of PSI and slower than Windows' instantaneous
## count (a one-minute average rises over tens of seconds and decays as
## slowly), which makes the gate's closing late and its reopening later: it
## errs toward not admitting reclaimed work and not widening just after a
## burst, never toward admitting into a host that is saturated now.
##
## The gate and the parser are pure; only ``readCpuPressure`` (and, on
## Windows, the PDH query it makes when no file overrides it) touches the
## system.

import std/strutils

when defined(windows) or defined(macosx):
  import std/cpuinfo

when defined(macosx):
  proc getloadavg(loadavg: ptr cdouble; nelem: cint): cint
    {.importc: "getloadavg", header: "<stdlib.h>".}

const
  DefaultCpuPressureFile* = "/proc/pressure/cpu"
  DefaultPressureHighPct* = 22.0
    ## Above this the gate closes: reclaimed admission and widening stop,
    ## and declared grants above the floor wait. CALIBRATED (operator,
    ## 2026-12-02: keep admitting at about 110% load, hold beyond it):
    ## measured on a 32-CPU Linux host, PSI *some* `avg10` read about 9-12
    ## at 1.0x load (runnable threads per logical CPU), 10-16 at about 1.1x
    ## and 21-25 at about 1.3x, so the gate closes at about 1.3x.
  DefaultPressureLowPct* = 14.0
    ## Below this the gate opens again: above every reading measured at
    ## about 1.1x load, so a host running at 110% after a closure admits.
  DefaultPressureMaxHoldMillis* = 10_000'i64
    ## How long a request the closed gate holds waits before it may be
    ## granted at its minimum width anyway (`admission.pressure-max-hold`):
    ## one window of PSI's `avg10`, so the signal has had the time to show
    ## the last grants before the next ones are let through.
  PressureHoldGrantsPerSlots* = 8'u32
    ## The default `admission.pressure-hold-grants`: one request per this
    ## many CPU slots of the budget may go past the closed gate on its timer
    ## in one `pressure-max-hold` interval, host-wide, so the timer can add
    ## a host's worth of minimum-width leases only over this many intervals
    ## whatever the host's size.
  MinPressureHoldGrants* = 2'u32
    ## The default's lower bound: several, even on a small host.
  MaxPressureHoldGrants* = 1_000'u32
    ## The largest `admission.pressure-hold-grants` accepted.
  CpuPressureReadIntervalMillis* = 500'i64
    ## The most often the signal is read. The kernel recomputes ``avg10``
    ## every two seconds, so reading it more often learns nothing.
  WindowsQueuePressureScale* = 70.0
    ## Pressure units per ready-but-waiting thread per logical processor, used
    ## to normalize Windows' ``\System\Processor Queue Length`` (a raw thread
    ## count) onto the gate's 0..100 scale:
    ## ``min(100, queueLength / logicalProcessors * WindowsQueuePressureScale)``.
    ## Chosen so the shared thresholds mean about the same load as PSI's on
    ## Linux (2026-12-02 calibration, above): a host at 1.1x load (0.1
    ## waiting thread per core) reads 7 and the gate stays open; the default
    ## close point (22) is reached at about 1.31x, and the reopen point (14)
    ## at 1.2x.

  QueuePressureScale* = WindowsQueuePressureScale
    ## The same normalization scale, named for the platforms that read a run
    ## queue (macOS as well as Windows).

type
  CpuPressureSample* = object
    ## One reading of a pressure signal on the gate's 0..100 scale. The
    ## I/O gate (``io_pressure``) reuses this type and the gate below: its
    ## reading (PSI *some* avg10, or a disk busy share) sits in the same
    ## field, whose name is the CPU signal's. So does the memory-pressure
    ## gate's (``memory_pressure``, PSI *full* avg10).
    available*: bool
    someAvg10Pct*: float64
    detail*: string
      ## Why it is unavailable, when it is.

  CpuPressureGate* = object
    closed*: bool
      ## Reclaimed admission and widening are stopped, and declared grants
      ## above the floor wait on the timer.
    lastSample*: CpuPressureSample
    lastReadMillis*: int64
    read*: bool
      ## At least one reading has been attempted.
    closures*: uint64
      ## How many times the gate has closed (for inspection).
    closedAtMillis*: int64
      ## When it last closed (the reading's time; 0: never). A request the
      ## gate held before then waited through an opening, and its wait
      ## starts again.

proc parsePsiAvg10*(text, line: string): CpuPressureSample =
  ## The ``avg10`` of one line of a PSI file (``some`` or ``full``):
  ## ``some avg10=1.23 avg60=0.40 avg300=0.10 total=123456``. Unavailable,
  ## with the reason, when there is no such line or field or it is not a
  ## number in 0..100. Shared by the CPU signal (``some``), the I/O
  ## signal (``io_pressure.LinuxIoPressureLine``, ``some``) and the memory
  ## signal (``full``, ``memory_pressure``), which is why the line is a
  ## parameter.
  for row in text.splitLines():
    let fields = row.strip().splitWhitespace()
    if fields.len == 0 or fields[0] != line:
      continue
    for field in fields[1 .. ^1]:
      if field.startsWith("avg10="):
        let raw = field["avg10=".len .. ^1]
        var value = 0.0
        try:
          value = parseFloat(raw)
        except ValueError:
          return CpuPressureSample(available: false,
            detail: "avg10 is not a number: " & raw)
        if value < 0.0 or value > 100.0 or value != value:
          return CpuPressureSample(available: false,
            detail: "avg10 out of range: " & raw)
        return CpuPressureSample(available: true, someAvg10Pct: value)
    return CpuPressureSample(available: false,
      detail: "the " & line & " line has no avg10")
  CpuPressureSample(available: false, detail: "no " & line & " line")

proc parseCpuPressure*(text: string): CpuPressureSample =
  ## The ``some`` line's ``avg10`` from a PSI file.
  parsePsiAvg10(text, "some")

proc readCpuPressureFile(path: string): CpuPressureSample =
  ## Read and parse a PSI-format file. Portable text: the same on every
  ## platform, which is what lets ``--cpu-pressure-file`` hold the signal for
  ## tests wherever they run.
  let text =
    try:
      readFile(path)
    except IOError, OSError:
      return CpuPressureSample(available: false,
        detail: "cannot read " & path)
  result = parseCpuPressure(text)
  if not result.available:
    result.detail = path & ": " & result.detail

when defined(windows):
  type
    PdhHandle = int
      ## A ``PDH_HQUERY`` / ``PDH_HCOUNTER``: HANDLE-sized, 0 until opened.
    PdhCounterValueDouble {.pure.} = object
      ## ``PDH_FMT_COUNTERVALUE`` read as a double: a ``DWORD`` status, then
      ## (after the natural 8-byte alignment the union forces) the value.
      cStatus: uint32
      reserved: uint32
      doubleValue: float64

  const
    PdhErrorSuccess = 0'i32
    PdhFmtDouble = 0x00000200'u32
    ProcessorQueueLengthCounter = "\\System\\Processor Queue Length"

  proc pdhOpenQueryW(dataSource: WideCString; userData: uint;
    query: ptr PdhHandle): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhOpenQueryW".}
  proc pdhAddEnglishCounterW(query: PdhHandle; counterPath: WideCString;
    userData: uint; counter: ptr PdhHandle): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhAddEnglishCounterW".}
  proc pdhCollectQueryData(query: PdhHandle): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhCollectQueryData".}
  proc pdhGetFormattedCounterValue(counter: PdhHandle; format: uint32;
    counterType: ptr uint32; value: ptr PdhCounterValueDouble): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhGetFormattedCounterValue".}
  proc pdhCloseQuery(query: PdhHandle): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhCloseQuery".}

  proc readWindowsProcessorQueuePressure(): CpuPressureSample =
    ## The production default on Windows: ``\System\Processor Queue Length``
    ## through PDH, normalized onto the gate's 0..100 scale. The counter is
    ## instantaneous, so one ``PdhCollectQueryData`` suffices (unlike a rate
    ## counter, which needs two). ``PdhAddEnglishCounterW`` names the counter
    ## in English whatever the host locale is.
    var query: PdhHandle = 0
    if pdhOpenQueryW(nil, 0, addr query) != PdhErrorSuccess:
      return CpuPressureSample(available: false,
        detail: "PdhOpenQueryW failed")
    defer: discard pdhCloseQuery(query)
    var counter: PdhHandle = 0
    if pdhAddEnglishCounterW(query,
        newWideCString(ProcessorQueueLengthCounter), 0, addr counter) !=
        PdhErrorSuccess:
      return CpuPressureSample(available: false,
        detail: "PdhAddEnglishCounterW(" & ProcessorQueueLengthCounter &
          ") failed")
    if pdhCollectQueryData(query) != PdhErrorSuccess:
      return CpuPressureSample(available: false,
        detail: "PdhCollectQueryData failed")
    var value: PdhCounterValueDouble
    var counterType: uint32 = 0
    if pdhGetFormattedCounterValue(counter, PdhFmtDouble, addr counterType,
        addr value) != PdhErrorSuccess:
      return CpuPressureSample(available: false,
        detail: "PdhGetFormattedCounterValue failed")
    let cores = max(1, countProcessors())
    var pct = value.doubleValue / float64(cores) * WindowsQueuePressureScale
    if pct < 0.0: pct = 0.0
    if pct > 100.0: pct = 100.0
    CpuPressureSample(available: true, someAvg10Pct: pct)

proc queuePressureFromLoad*(load: float64; logicalProcessors: int):
    CpuPressureSample =
  ## The macOS normalization, pure so it is tested without a loaded host:
  ## the waiting threads are ``load - logicalProcessors`` (floored at 0),
  ## and the pressure is ``min(100, waiting / logicalProcessors * scale)``.
  ## A negative, NaN or infinite load, or no processors, is unavailable.
  if logicalProcessors < 1:
    return CpuPressureSample(available: false,
      detail: "no logical processors")
  if load != load or load < 0.0 or load > 1.0e12:
    return CpuPressureSample(available: false,
      detail: "load average out of range")
  let cores = float64(logicalProcessors)
  var pct = max(0.0, load - cores) / cores * QueuePressureScale
  if pct > 100.0: pct = 100.0
  CpuPressureSample(available: true, someAvg10Pct: pct)

when defined(macosx):
  proc readMacosRunQueuePressure(): CpuPressureSample =
    ## The production default on macOS: the 1-minute load average.
    var avg: array[3, cdouble]
    if getloadavg(addr avg[0], 1) < 1:
      return CpuPressureSample(available: false,
        detail: "getloadavg failed")
    queuePressureFromLoad(float64(avg[0]), countProcessors())

proc readCpuPressure*(path: string): CpuPressureSample =
  ## Read the CPU pressure signal. A ``--cpu-pressure-file`` override (any
  ## path but the default) is read as a PSI-format file on every platform;
  ## with no override, Linux reads the default PSI file, Windows the native
  ## PDH queue-length reader, and macOS the run queue estimated from the
  ## load average.
  when defined(macosx):
    if path == DefaultCpuPressureFile:
      readMacosRunQueuePressure()
    else:
      readCpuPressureFile(path)
  elif defined(windows):
    if path == DefaultCpuPressureFile:
      readWindowsProcessorQueuePressure()
    else:
      readCpuPressureFile(path)
  else:
    readCpuPressureFile(path)

proc observe*(gate: var CpuPressureGate; sample: CpuPressureSample;
              highPct, lowPct: float64; nowMillis: int64) =
  ## Fold one reading into the gate (the hysteresis in the module header).
  gate.lastSample = sample
  gate.lastReadMillis = nowMillis
  gate.read = true
  if not sample.available:
    return
  if not gate.closed and sample.someAvg10Pct > highPct:
    gate.closed = true
    gate.closedAtMillis = nowMillis
    inc gate.closures
  elif gate.closed and sample.someAvg10Pct < lowPct:
    gate.closed = false

proc due*(gate: CpuPressureGate; nowMillis: int64): bool =
  ## Whether a new reading should be taken now.
  not gate.read or nowMillis - gate.lastReadMillis >=
    CpuPressureReadIntervalMillis

proc allowsReclaim*(gate: CpuPressureGate): bool =
  ## Reclaimed admission needs a reading, and an open gate: without the
  ## signal a prediction that is wrong would go uncorrected.
  gate.lastSample.available and not gate.closed

proc allowsWidening*(gate: CpuPressureGate): bool =
  ## Widening stops while the gate is closed; with no signal it proceeds as
  ## it did before the gate existed.
  not (gate.lastSample.available and gate.closed)
