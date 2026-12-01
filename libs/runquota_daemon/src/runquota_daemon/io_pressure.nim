## Host I/O pressure: the signal behind the I/O admission gate
## (reprobuild-pm Build-Engine-And-Scheduler.md, § Resource Vectors, "I/O
## pressure as an admission input").
##
## WHY A SECOND SIGNAL. CPU pressure says runnable threads wait for a
## processor; I/O pressure says tasks wait for the disk. A host can show
## either without the other, and only this one says that more CPU-bound work
## fits while more disk-bound work does not. The gate it drives holds only
## requests whose I/O class is ``io-heavy`` or ``exclusive-io``.
##
## WHAT IT READS, normalized to 0..100 on every platform:
##
## * LINUX: the *full* ``avg10`` of ``/proc/pressure/io``
##   (https://docs.kernel.org/accounting/psi.html): the share of the last
##   ten seconds in which EVERY non-idle task was stalled on I/O at once.
##   ``full``, not ``some``: ``some`` rises with mere activity (one task
##   waiting on a read while the others run), ``full`` only with saturation.
## * MACOS: the busy share of the block-storage drivers from IOKit, the
##   ``Statistics`` dictionary of every ``IOBlockStorageDriver``
##   (``Total Time (Read)`` + ``Total Time (Write)``, cumulative
##   nanoseconds the driver spent serving requests,
##   https://developer.apple.com/documentation/iokit/iostoragedriver), as
##   the increase since the previous reading over the wall time between
##   them, averaged over the drivers (the counterpart of Windows' ``_Total``
##   instance). Requests that overlap can add up to more than the wall time;
##   the share is clamped at 100.
## * WINDOWS: ``\PhysicalDisk(_Total)\% Idle Time`` through PDH
##   (https://learn.microsoft.com/windows/win32/perfctrs/using-the-pdh-functions-to-consume-counter-data),
##   busy = 100 - idle, clamped to 0..100 (``_Total`` idle can read above
##   100 on hosts with several disks).
##
## The macOS and Windows figures are RATES over the interval since the
## previous reading, so their reader keeps state between reads (the IOKit
## counters, the open PDH query) and the first reading only takes the
## baseline, reported unavailable. The gate leaves its state alone on an
## unavailable reading, as it does for the CPU signal. The interval is the
## time since the previous reading, which the gate's cadence keeps at 500 ms
## or more; after a quiet spell it is longer, and the figure is then the
## average over it.
##
## A FILE OVERRIDE (``runquotad --io-pressure-file``) is read as PSI text on
## every platform, its ``full`` line, which is how tests hold the signal.
##
## THE GATE is ``cpu_pressure``'s ``CpuPressureGate`` with its own
## thresholds (``admission.io-pressure-high`` / ``-low``): the same
## hysteresis, cadence and inspection fields, not a second implementation.


import ./cpu_pressure

const
  DefaultIoPressureFile* = "/proc/pressure/io"
  DefaultIoPressureHighPct* = 60.0
    ## Above this, io-heavy and exclusive-io requests are held.
  DefaultIoPressureLowPct* = 30.0
    ## Below this, they are admitted again.

proc parseIoPressure*(text: string): CpuPressureSample =
  ## The ``full`` line's ``avg10`` from a PSI file.
  parsePsiAvg10(text, "full")

proc ioBusyFromIdlePct*(idlePct: float64): CpuPressureSample =
  ## Windows: the disk's busy share from PDH's ``% Idle Time``.
  if idlePct != idlePct:
    return CpuPressureSample(available: false, detail: "idle time is NaN")
  CpuPressureSample(available: true,
    someAvg10Pct: min(100.0, max(0.0, 100.0 - idlePct)))

proc ioBusyShare*(busyDeltaNanos, wallDeltaNanos: uint64;
                  drivers: int): CpuPressureSample =
  ## macOS: the mean busy share of ``drivers`` block-storage drivers whose
  ## busy time summed to ``busyDeltaNanos`` over ``wallDeltaNanos``.
  if wallDeltaNanos == 0'u64:
    return CpuPressureSample(available: false, detail: "no time elapsed")
  if drivers < 1:
    return CpuPressureSample(available: false,
      detail: "no block-storage driver")
  let pct = float64(busyDeltaNanos) / float64(wallDeltaNanos) /
    float64(drivers) * 100.0
  CpuPressureSample(available: true, someAvg10Pct: min(100.0, max(0.0, pct)))

proc readPsiFile(path: string): CpuPressureSample =
  let text =
    try:
      readFile(path)
    except IOError, OSError:
      return CpuPressureSample(available: false,
        detail: "cannot read " & path)
  result = parseIoPressure(text)
  if not result.available:
    result.detail = path & ": " & result.detail

# ---------------------------------------------------------------------------
# macOS: IOKit, loaded at run time (``dynlib``), so the daemon gains no
# link-time framework dependency.
# ---------------------------------------------------------------------------

when defined(macosx):
  import std/monotimes

  const
    IoKitLib = "/System/Library/Frameworks/IOKit.framework/IOKit"
    CoreFoundationLib =
      "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
    KCFNumberSInt64Type = 4'i32
    KCFStringEncodingUTF8 = 0x08000100'u32

  type
    MachPort = uint32
    CFTypeRef = pointer

  proc ioServiceMatching(name: cstring): CFTypeRef
    {.cdecl, dynlib: IoKitLib, importc: "IOServiceMatching".}
  proc ioServiceGetMatchingServices(mainPort: MachPort; matching: CFTypeRef;
    iter: ptr MachPort): int32
    {.cdecl, dynlib: IoKitLib, importc: "IOServiceGetMatchingServices".}
  proc ioIteratorNext(iter: MachPort): MachPort
    {.cdecl, dynlib: IoKitLib, importc: "IOIteratorNext".}
  proc ioObjectRelease(obj: MachPort): int32
    {.cdecl, dynlib: IoKitLib, importc: "IOObjectRelease".}
  proc ioRegistryEntryCreateCFProperty(entry: MachPort; key: CFTypeRef;
    allocator: pointer; options: uint32): CFTypeRef
    {.cdecl, dynlib: IoKitLib, importc: "IORegistryEntryCreateCFProperty".}
  proc cfStringCreateWithCString(alloc: pointer; cStr: cstring;
    encoding: uint32): CFTypeRef
    {.cdecl, dynlib: CoreFoundationLib, importc: "CFStringCreateWithCString".}
  proc cfDictionaryGetValue(dict: CFTypeRef; key: CFTypeRef): CFTypeRef
    {.cdecl, dynlib: CoreFoundationLib, importc: "CFDictionaryGetValue".}
  proc cfNumberGetValue(number: CFTypeRef; theType: int32;
    valuePtr: pointer): bool
    {.cdecl, dynlib: CoreFoundationLib, importc: "CFNumberGetValue".}
  proc cfRelease(cf: CFTypeRef)
    {.cdecl, dynlib: CoreFoundationLib, importc: "CFRelease".}

  proc cfString(text: string): CFTypeRef =
    cfStringCreateWithCString(nil, cstring(text), KCFStringEncodingUTF8)

  proc numberIn(dict, key: CFTypeRef): uint64 =
    let value = cfDictionaryGetValue(dict, key)
    if value == nil:
      return 0'u64
    var raw = 0'i64
    if cfNumberGetValue(value, KCFNumberSInt64Type, addr raw) and raw > 0:
      uint64(raw)
    else:
      0'u64

  proc readBlockStorageBusyNanos(busy: var uint64;
                                 drivers: var int): bool =
    ## Sum ``Total Time (Read)`` + ``Total Time (Write)`` over every
    ## ``IOBlockStorageDriver``. ``IOServiceGetMatchingServices`` consumes
    ## the matching dictionary; the iterator and each service are released.
    busy = 0'u64
    drivers = 0
    var iter: MachPort = 0
    # Port 0 is ``kIOMainPortDefault`` (``kIOMasterPortDefault``).
    if ioServiceGetMatchingServices(0, ioServiceMatching("IOBlockStorageDriver"),
        addr iter) != 0:
      return false
    defer: discard ioObjectRelease(iter)
    let statsKey = cfString("Statistics")
    let readKey = cfString("Total Time (Read)")
    let writeKey = cfString("Total Time (Write)")
    defer:
      cfRelease(statsKey)
      cfRelease(readKey)
      cfRelease(writeKey)
    while true:
      let service = ioIteratorNext(iter)
      if service == 0:
        break
      let stats = ioRegistryEntryCreateCFProperty(service, statsKey, nil, 0)
      if stats != nil:
        busy += numberIn(stats, readKey) + numberIn(stats, writeKey)
        inc drivers
        cfRelease(stats)
      discard ioObjectRelease(service)
    true

# ---------------------------------------------------------------------------
# Windows: PDH, with the query kept open between reads (``% Idle Time`` is a
# rate counter: it needs two collections, and the previous read is the
# first).
# ---------------------------------------------------------------------------

when defined(windows):
  type
    PdhHandle = int
    PdhCounterValueDouble {.pure.} = object
      cStatus: uint32
      reserved: uint32
      doubleValue: float64

  const
    PdhErrorSuccess = 0'i32
    PdhFmtDouble = 0x00000200'u32
    PdhFmtNoCap100 = 0x00008000'u32
    DiskIdleCounter = "\\PhysicalDisk(_Total)\\% Idle Time"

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

type
  IoPressureReader* = object
    ## Reads the I/O signal; keeps what a rate needs between reads.
    path*: string
      ## ``DefaultIoPressureFile`` for the platform's native signal, any
      ## other path for a PSI-format override.
    when defined(macosx):
      baselined: bool
      lastBusyNanos: uint64
      lastWallNanos: int64
    when defined(windows):
      query: PdhHandle
      counter: PdhHandle
      collected: bool

proc initIoPressureReader*(path = DefaultIoPressureFile): IoPressureReader =
  IoPressureReader(path: path)

proc close*(reader: var IoPressureReader) =
  ## Release what a native reader holds (the Windows PDH query).
  when defined(windows):
    if reader.query != 0:
      discard pdhCloseQuery(reader.query)
      reader.query = 0
      reader.counter = 0
      reader.collected = false

proc readNative(reader: var IoPressureReader): CpuPressureSample =
  when defined(macosx):
    var busy = 0'u64
    var drivers = 0
    if not readBlockStorageBusyNanos(busy, drivers):
      return CpuPressureSample(available: false,
        detail: "IOServiceGetMatchingServices(IOBlockStorageDriver) failed")
    let wall = getMonoTime().ticks
    if not reader.baselined or busy < reader.lastBusyNanos or
        wall <= reader.lastWallNanos:
      # The first reading, or the drivers changed (a disk detached and its
      # counters went with it): take a new baseline.
      reader.baselined = true
      reader.lastBusyNanos = busy
      reader.lastWallNanos = wall
      return CpuPressureSample(available: false,
        detail: "IOKit block-storage busy time: baseline taken")
    result = ioBusyShare(busy - reader.lastBusyNanos,
      uint64(wall - reader.lastWallNanos), drivers)
    reader.lastBusyNanos = busy
    reader.lastWallNanos = wall
  elif defined(windows):
    if reader.query == 0:
      if pdhOpenQueryW(nil, 0, addr reader.query) != PdhErrorSuccess:
        reader.query = 0
        return CpuPressureSample(available: false,
          detail: "PdhOpenQueryW failed")
      if pdhAddEnglishCounterW(reader.query, newWideCString(DiskIdleCounter),
          0, addr reader.counter) != PdhErrorSuccess:
        reader.close()
        return CpuPressureSample(available: false,
          detail: "PdhAddEnglishCounterW(" & DiskIdleCounter & ") failed")
    if pdhCollectQueryData(reader.query) != PdhErrorSuccess:
      return CpuPressureSample(available: false,
        detail: "PdhCollectQueryData failed")
    if not reader.collected:
      reader.collected = true
      return CpuPressureSample(available: false,
        detail: DiskIdleCounter & ": baseline taken")
    var value: PdhCounterValueDouble
    var counterType: uint32 = 0
    if pdhGetFormattedCounterValue(reader.counter,
        PdhFmtDouble or PdhFmtNoCap100, addr counterType, addr value) !=
        PdhErrorSuccess:
      return CpuPressureSample(available: false,
        detail: "PdhGetFormattedCounterValue(" & DiskIdleCounter & ") failed")
    ioBusyFromIdlePct(value.doubleValue)
  else:
    readPsiFile(DefaultIoPressureFile)

proc read*(reader: var IoPressureReader): CpuPressureSample =
  ## One reading: the override file when one is named, else the platform's
  ## native signal.
  if reader.path != DefaultIoPressureFile:
    return readPsiFile(reader.path)
  reader.readNative()
