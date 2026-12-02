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
## WHAT IT READS, normalized to 0..100 on every platform, and on macOS and
## Windows THE BUSIEST DISK (one saturated disk among idle ones is what
## matters; a mean over disks would hide it):
##
## * LINUX: the *some* ``avg10`` of ``/proc/pressure/io``
##   (https://docs.kernel.org/accounting/psi.html), ``LinuxIoPressureLine``:
##   the share of time at least one task waited on I/O, weighted by the
##   non-idle CPUs. The operator chose *some* on 2026-12-02 over the *full*
##   line the design first named: runnable CPU-bound work on a CPU clears
##   *full* for it, so the gate's own backfill of idle CPUs would hide a
##   saturated disk and make the gate oscillate, while *some* is not masked
##   that way. Its cost: one I/O-bound job on an otherwise idle host reads
##   high and holds the next io-heavy request (the timer still lets one
##   through per `pressure-max-hold`).
## * MACOS: the requests in flight on the busiest block-storage driver,
##   from IOKit's ``Statistics`` of every ``IOBlockStorageDriver``
##   (``Total Time (Read)`` + ``Total Time (Write)``, cumulative
##   nanoseconds summed over every request served,
##   https://developer.apple.com/documentation/iokit/iostoragedriver). The
##   increase over the wall time between two readings is the MEAN NUMBER
##   OF REQUESTS IN FLIGHT (latencies of concurrent requests add up), not a
##   busy share; ``InFlightPressureScale`` maps it to 0..100.
## * WINDOWS: ``\PhysicalDisk(*)\% Idle Time`` through PDH
##   (https://learn.microsoft.com/windows/win32/perfctrs/using-the-pdh-functions-to-consume-counter-data),
##   every instance but ``_Total`` (which sums or averages them), busy =
##   100 - the lowest idle, clamped to 0..100.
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
  LinuxIoPressureLine* = "some"
    ## Which line of ``/proc/pressure/io`` (and of a ``--io-pressure-file``)
    ## the gate reads: "some" (the operator's decision, 2026-12-02) or
    ## "full". The module header says what each costs; this constant is the
    ## only place the choice is made.
  InFlightPressureScale* = 25.0
    ## macOS: pressure units per request in flight on the busiest driver,
    ## so 60 (the default close point) is 2.4 requests in flight on average
    ## and 30 (the reopen point) 1.2; four or more read 100.
  DefaultIoPressureFile* = "/proc/pressure/io"
  DefaultIoPressureHighPct* = 60.0
    ## Above this, io-heavy and exclusive-io requests are held.
  DefaultIoPressureLowPct* = 30.0
    ## Below this, they are admitted again.

proc parseIoPressure*(text: string): CpuPressureSample =
  ## The ``LinuxIoPressureLine`` line's ``avg10`` from a PSI file.
  parsePsiAvg10(text, LinuxIoPressureLine)

proc ioBusyFromIdlePcts*(instances: openArray[(string, float64)]):
    CpuPressureSample =
  ## Windows: the busiest disk's busy share, 100 - the lowest ``% Idle
  ## Time`` over the instances, ``_Total`` left out. Unavailable with no
  ## disk, or a reading that is not a number.
  var lowest = Inf
  var disks = 0
  for (name, idle) in instances:
    if name == "_Total":
      continue
    if idle != idle:
      return CpuPressureSample(available: false,
        detail: "idle time of " & name & " is NaN")
    lowest = min(lowest, idle)
    inc disks
  if disks == 0:
    return CpuPressureSample(available: false, detail: "no physical disk")
  CpuPressureSample(available: true,
    someAvg10Pct: min(100.0, max(0.0, 100.0 - lowest)))

proc ioInFlightPressure*(requestNanos: openArray[uint64];
                         wallDeltaNanos: uint64): CpuPressureSample =
  ## macOS: each driver's request time over ``wallDeltaNanos`` is its mean
  ## number of requests in flight; the busiest, times
  ## ``InFlightPressureScale``, clamped to 100.
  if wallDeltaNanos == 0'u64:
    return CpuPressureSample(available: false, detail: "no time elapsed")
  if requestNanos.len == 0:
    return CpuPressureSample(available: false,
      detail: "no block-storage driver")
  var busiest = 0.0
  for nanos in requestNanos:
    busiest = max(busiest, float64(nanos) / float64(wallDeltaNanos))
  CpuPressureSample(available: true,
    someAvg10Pct: min(100.0, busiest * InFlightPressureScale))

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
  proc ioRegistryEntryGetRegistryEntryID(entry: MachPort;
    entryId: ptr uint64): int32
    {.cdecl, dynlib: IoKitLib, importc: "IORegistryEntryGetRegistryEntryID".}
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

  proc readBlockStorageRequestNanos(
      drivers: var seq[(uint64, uint64)]): bool =
    ## ``Total Time (Read)`` + ``Total Time (Write)`` of every
    ## ``IOBlockStorageDriver``, keyed by its registry entry id so the next
    ## reading compares each driver with itself.
    ## ``IOServiceGetMatchingServices`` consumes the matching dictionary;
    ## the iterator and each service are released.
    drivers.setLen(0)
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
      var entryId = 0'u64
      let stats = ioRegistryEntryCreateCFProperty(service, statsKey, nil, 0)
      if stats != nil:
        if ioRegistryEntryGetRegistryEntryID(service, addr entryId) == 0:
          drivers.add((entryId,
            numberIn(stats, readKey) + numberIn(stats, writeKey)))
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
    PdhMoreData = cast[int32](0x800007D2'u32)
      ## `PDH_MORE_DATA`: the buffer-sizing call's expected answer.
    DiskIdleCounter = "\\PhysicalDisk(*)\\% Idle Time"

  proc pdhOpenQueryW(dataSource: WideCString; userData: uint;
    query: ptr PdhHandle): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhOpenQueryW".}
  proc pdhAddEnglishCounterW(query: PdhHandle; counterPath: WideCString;
    userData: uint; counter: ptr PdhHandle): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhAddEnglishCounterW".}
  proc pdhCollectQueryData(query: PdhHandle): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhCollectQueryData".}
  proc pdhCloseQuery(query: PdhHandle): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhCloseQuery".}

  type
    PdhFmtCounterValueItemDouble {.pure.} = object
      ## ``PDH_FMT_COUNTERVALUE_ITEM_W`` read as a double: the instance
      ## name, then the value (``PDH_FMT_COUNTERVALUE``).
      szName: WideCString
      value: PdhCounterValueDouble

  proc pdhGetFormattedCounterArrayW(counter: PdhHandle; format: uint32;
    bufferSize: ptr uint32; itemCount: ptr uint32;
    items: pointer): int32
    {.stdcall, dynlib: "pdh.dll", importc: "PdhGetFormattedCounterArrayW".}

type
  IoPressureReader* = object
    ## Reads the I/O signal; keeps what a rate needs between reads.
    path*: string
      ## ``DefaultIoPressureFile`` for the platform's native signal, any
      ## other path for a PSI-format override.
    when defined(macosx):
      baselined: bool
      lastDrivers: seq[(uint64, uint64)]
        ## Each driver's registry entry id and request time at the last
        ## reading.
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
    var drivers: seq[(uint64, uint64)] = @[]
    if not readBlockStorageRequestNanos(drivers):
      return CpuPressureSample(available: false,
        detail: "IOServiceGetMatchingServices(IOBlockStorageDriver) failed")
    let wall = getMonoTime().ticks
    let first = not reader.baselined or wall <= reader.lastWallNanos
    # Each driver against its own previous reading; a driver that is new
    # (a disk attached) or whose counter went back (re-registered) has no
    # interval yet and counts nothing this time.
    var deltas: seq[uint64] = @[]
    for (entryId, nanos) in drivers:
      for (lastId, lastNanos) in reader.lastDrivers:
        if lastId == entryId and nanos >= lastNanos:
          deltas.add(nanos - lastNanos)
    let interval = uint64(max(0'i64, wall - reader.lastWallNanos))
    reader.baselined = true
    reader.lastDrivers = drivers
    reader.lastWallNanos = wall
    if first:
      return CpuPressureSample(available: false,
        detail: "IOKit block-storage request time: baseline taken")
    result = ioInFlightPressure(deltas, interval)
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
    # Every instance: the first call sizes the buffer, the second fills it
    # (https://learn.microsoft.com/windows/win32/api/pdh/nf-pdh-pdhgetformattedcounterarrayw).
    var bufferSize = 0'u32
    var itemCount = 0'u32
    let sizing = pdhGetFormattedCounterArrayW(reader.counter,
      PdhFmtDouble or PdhFmtNoCap100, addr bufferSize, addr itemCount, nil)
    if sizing != PdhMoreData or bufferSize == 0'u32:
      return CpuPressureSample(available: false,
        detail: "PdhGetFormattedCounterArrayW(" & DiskIdleCounter &
          ") sizing failed")
    var buffer = newSeq[byte](int(bufferSize))
    if pdhGetFormattedCounterArrayW(reader.counter,
        PdhFmtDouble or PdhFmtNoCap100, addr bufferSize, addr itemCount,
        addr buffer[0]) != PdhErrorSuccess:
      return CpuPressureSample(available: false,
        detail: "PdhGetFormattedCounterArrayW(" & DiskIdleCounter & ") failed")
    let items = cast[ptr UncheckedArray[PdhFmtCounterValueItemDouble]](
      addr buffer[0])
    var instances: seq[(string, float64)] = @[]
    for i in 0 ..< int(itemCount):
      # PDH_CSTATUS_VALID_DATA (0) and PDH_CSTATUS_NEW_DATA (1) both carry
      # a value; anything else is a counter with nothing to say.
      if items[i].value.cStatus <= 1'u32:
        instances.add(($items[i].szName, items[i].value.doubleValue))
    ioBusyFromIdlePcts(instances)
  else:
    readPsiFile(DefaultIoPressureFile)

proc read*(reader: var IoPressureReader): CpuPressureSample =
  ## One reading: the override file when one is named, else the platform's
  ## native signal.
  if reader.path != DefaultIoPressureFile:
    return readPsiFile(reader.path)
  reader.readNative()
