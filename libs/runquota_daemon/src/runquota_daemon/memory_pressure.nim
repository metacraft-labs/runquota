## Host memory pressure: the signal behind the memory-pressure admission
## gate, and the gate itself.
##
## WHY A GATE OF ITS OWN. The memory-heavy fit rule (`memory_fit`) asks
## whether a request fits the memory the host has free. A host can have
## plenty free and still stall on memory: reclaim, page-cache thrashing and
## swap make every runnable task wait while `MemAvailable` stays high. Linux
## PSI measures that stall directly, and new work only adds to it.
##
## WHAT IT READS (Linux only): the *full* ``avg10`` of
## ``/proc/pressure/memory`` (https://docs.kernel.org/accounting/psi.html),
## ``MemoryPressureLine``: the share of the last ten seconds in which EVERY
## non-idle task was stalled on memory at once. *full* measures what new
## work would add to; ``avg10`` reacts within seconds, where ``avg60`` would
## trail a storm by a minute on the way in and again on the way out.
## Flapping is bounded by the gap between the thresholds and by the
## smallest closed time, not by a slower average. A file override
## (``runquotad --memory-psi-file``) is read the same way, its *full* line,
## which is how tests hold the signal. It is read at most every
## ``CpuPressureReadIntervalMillis`` (500 ms), the CPU and I/O gates'
## cadence, with their parser (``cpu_pressure.parsePsiAvg10``).
##
## MACOS AND WINDOWS: NO RULE. Their memory-pressure signals are not PSI and
## are not read for this gate; the `memory-pressure` measurement is refused
## there (``memoryPressureRefusal``).
##
## THE GATE (``MemoryPressureGate``), pure: every time is passed in.
##
## * It CLOSES as soon as the reading is above ``high``, in any state, also
##   moments after it opened: a storm that comes back is stopped at once.
## * It OPENS when the reading is below ``low`` and it has been closed for
##   at least ``minHold``; a dip below ``low`` sooner keeps it closed. That
##   smallest closed time is what bounds flapping.
## * In between, it keeps its state; it starts open.
## * THE OPENING WINDOW: PSI shows the effect of new work only seconds
##   later, so for the first ``minHold`` after it opens at most one new
##   top-level grant is made per ``openStep``.
## * THE MAX HOLD: while it is closed, the oldest waiting top-level request
##   may be granted once the gate has been closed for ``maxHold`` (if every
##   other rule admits it), and the window starts again with that grant: a
##   host whose pressure comes from work outside RunQuota is slowed, never
##   stopped.
##
## A reading that cannot be taken (no PSI: an older kernel, PSI turned off
## at boot, a container that hides the file) leaves the state alone, and an
## unavailable last reading holds nothing (``holds``). It is not an error.

import std/strutils

import ./cpu_pressure

const
  MemoryPressureLine* = "full"
    ## Which line of ``/proc/pressure/memory`` (and of a
    ## ``--memory-psi-file``) the gate reads.
  DefaultMemoryPressureFile* = "/proc/pressure/memory"
  DefaultMemoryPressureHighPct* = 40.0
    ## Above this the gate closes (`admission.memory-pressure-high`).
  DefaultMemoryPressureLowPct* = 15.0
    ## Below this, once closed for the smallest time, it opens
    ## (`admission.memory-pressure-low`).
  MinMemoryPressureGapPct* = 10.0
    ## `memory-pressure-high` must be at least this far above
    ## `memory-pressure-low`.
  DefaultMemoryPressureMinHoldMillis* = 30_000'i64
    ## The smallest closed time, and the length of the opening window
    ## (`admission.memory-pressure-min-hold`).
  DefaultMemoryPressureMaxHoldMillis* = 300_000'i64
    ## How long the gate is closed before the oldest waiting request may be
    ## granted, and the window between two such grants
    ## (`admission.memory-pressure-max-hold`).
  DefaultMemoryPressureOpenStepMillis* = 10_000'i64
    ## In the opening window, at most one new top-level grant per this
    ## (`admission.memory-pressure-open-step`).
  MemoryPressureLinuxOnly* = "memory pressure is read from Linux PSI only"
    ## Why the measurement is refused on any other OS.
  MemoryPressureWaitMessage* = "waiting on memory pressure"
    ## The start of every wait line the gate gives.

type
  MemoryPressureLimits* = object
    ## The gate's settings, from the host file (`[admission]
    ## memory-pressure-*`) or the defaults.
    highPct*: float64
    lowPct*: float64
    minHoldMillis*: int64
    maxHoldMillis*: int64
    openStepMillis*: int64

  MemoryGateHold* = enum
    ## What the gate does with one new top-level request.
    mghNone
      ## Nothing: the gate is open, its opening window has a grant left,
      ## the request is the oldest and the max hold has run, or there is
      ## no reading.
    mghClosed
      ## Held: the gate is closed.
    mghNextRequest
      ## Held: the gate is closed and this is the oldest waiting request,
      ## whose turn comes when the max hold runs out.
    mghOpening
      ## Held: the gate opened less than ``minHold`` ago and its one grant
      ## of this ``openStep`` has been made.

  MemoryPressureGate* = object
    closed*: bool
    lastSample*: CpuPressureSample
      ## The last reading (its figure is the *full* avg10, in the field
      ## named for the CPU signal).
    lastReadMillis*: int64
    read*: bool
      ## At least one reading has been attempted.
    closures*: uint64
      ## How many times the gate has closed (for inspection).
    closedAtMillis*: int64
      ## When it last closed (monotonic).
    maxHoldFromMillis*: int64
      ## Where the max-hold window runs from: the closure, or the last grant
      ## made while closed.
    opened*: bool
      ## It has opened since its last closure (the opening window applies
      ## from ``openedAtMillis``).
    openedAtMillis*: int64
    openGranted*: bool
      ## A grant was made in the opening window, at ``openGrantAtMillis``.
    openGrantAtMillis*: int64
    sinceUnixMillis*: int64
      ## Wall time of the last change of state (or of the first available
      ## reading); 0: none yet.
    unavailableLogged*: bool
      ## An unavailable reading has been logged (it is logged once).

proc defaultMemoryPressureLimits*(): MemoryPressureLimits =
  MemoryPressureLimits(highPct: DefaultMemoryPressureHighPct,
    lowPct: DefaultMemoryPressureLowPct,
    minHoldMillis: DefaultMemoryPressureMinHoldMillis,
    maxHoldMillis: DefaultMemoryPressureMaxHoldMillis,
    openStepMillis: DefaultMemoryPressureOpenStepMillis)

proc memoryPressureRefusal*(os: string): string =
  ## Why the `memory-pressure` measurement cannot be taken on ``os`` (a
  ## ``hostOS`` value), or "" on Linux. A parameter, so every OS's answer is
  ## tested on any host.
  if os == "linux": "" else: MemoryPressureLinuxOnly

proc memoryPressureThresholdProblem*(highPct, lowPct: float64): string =
  ## Why `memory-pressure-high` and `memory-pressure-low` (after the
  ## defaults fill an absent one) cannot stand together, or "".
  if highPct - lowPct < MinMemoryPressureGapPct:
    return "admission memory-pressure-high (" & $highPct &
      ") is less than " & $MinMemoryPressureGapPct &
      " above memory-pressure-low (" & $lowPct & "); the memory-pressure " &
      "gate closes above memory-pressure-high and opens below " &
      "memory-pressure-low, and a smaller gap would let it flap"
  ""

proc parseMemoryPressure*(text: string): CpuPressureSample =
  ## The ``MemoryPressureLine`` line's ``avg10`` from a PSI file.
  parsePsiAvg10(text, MemoryPressureLine)

proc readMemoryPressure*(path: string): CpuPressureSample =
  ## Read and parse ``path`` (``DefaultMemoryPressureFile`` or an override).
  ## Unavailable, with the reason, when it cannot be read or parsed.
  let text =
    try:
      readFile(path)
    except IOError, OSError:
      return CpuPressureSample(available: false,
        detail: "cannot read " & path)
  result = parseMemoryPressure(text)
  if not result.available:
    result.detail = path & ": " & result.detail

proc inOpeningWindow*(gate: MemoryPressureGate;
                      limits: MemoryPressureLimits; nowMillis: int64): bool =
  ## Open, and opened less than ``minHold`` ago.
  not gate.closed and gate.opened and
    nowMillis - gate.openedAtMillis < limits.minHoldMillis

proc observe*(gate: var MemoryPressureGate; sample: CpuPressureSample;
              limits: MemoryPressureLimits; nowMillis: int64;
              unixMillis = 0'i64) =
  ## Fold one reading into the gate (the rules in the module header).
  gate.lastSample = sample
  gate.lastReadMillis = nowMillis
  gate.read = true
  if not sample.available:
    return
  if gate.sinceUnixMillis == 0'i64:
    gate.sinceUnixMillis = unixMillis
  let pct = sample.someAvg10Pct
  if pct > limits.highPct:
    # IMMEDIATE, in any state: the opening window ends with it.
    if not gate.closed:
      gate.closed = true
      gate.closedAtMillis = nowMillis
      gate.maxHoldFromMillis = nowMillis
      gate.opened = false
      gate.openGranted = false
      gate.sinceUnixMillis = unixMillis
      inc gate.closures
  elif gate.closed and pct < limits.lowPct and
      nowMillis - gate.closedAtMillis >= limits.minHoldMillis:
    gate.closed = false
    gate.opened = true
    gate.openedAtMillis = nowMillis
    gate.openGranted = false
    gate.sinceUnixMillis = unixMillis

proc due*(gate: MemoryPressureGate; nowMillis: int64): bool =
  ## Whether a new reading should be taken now.
  not gate.read or nowMillis - gate.lastReadMillis >=
    CpuPressureReadIntervalMillis

proc holds*(gate: MemoryPressureGate; limits: MemoryPressureLimits;
            nowMillis: int64; oldest: bool): MemoryGateHold =
  ## What the gate does with a new top-level request now. ``oldest``: the
  ## request is the oldest waiting top-level request. Asking changes
  ## nothing; a grant that follows is told with ``noteGrant``.
  if not gate.lastSample.available:
    return mghNone
  if gate.closed:
    if not oldest:
      return mghClosed
    if nowMillis - gate.maxHoldFromMillis >= limits.maxHoldMillis:
      return mghNone
    return mghNextRequest
  if gate.inOpeningWindow(limits, nowMillis) and gate.openGranted and
      nowMillis - gate.openGrantAtMillis < limits.openStepMillis:
    return mghOpening
  mghNone

proc noteGrant*(gate: var MemoryPressureGate; limits: MemoryPressureLimits;
                nowMillis: int64) =
  ## A new top-level request was granted past the gate: while closed (the
  ## oldest, on the max hold) the max-hold window starts again; in the
  ## opening window, the step's one grant is used.
  if not gate.lastSample.available:
    return
  if gate.closed:
    gate.maxHoldFromMillis = nowMillis
  elif gate.inOpeningWindow(limits, nowMillis):
    gate.openGranted = true
    gate.openGrantAtMillis = nowMillis

proc memoryPctText*(pct: float64): string =
  ## A percentage as the wait line prints it: at most two decimals, no
  ## trailing zeros (`80`, `12.5`).
  result = formatFloat(pct, ffDecimal, 2)
  result.trimZeros()
  if result.endsWith('.'):
    result.setLen(result.len - 1)

proc memorySecondsText*(millis: int64): string =
  ## Milliseconds as seconds, as the wait line prints them: whole seconds
  ## plain (`10`), others with their decimals (`1.5`).
  if millis mod 1000 == 0:
    return $(millis div 1000)
  result = formatFloat(float64(millis) / 1000.0, ffDecimal, 3)
  result.trimZeros()

proc waitLine*(gate: MemoryPressureGate; limits: MemoryPressureLimits;
               hold: MemoryGateHold; nowMillis: int64): string =
  ## The message of a request the gate holds: what a client prints.
  case hold
  of mghNone:
    ""
  of mghClosed:
    # Above high it says so; at or below it (the figure is falling, or the
    # smallest closed time has not run), it says where the gate opens, so
    # the line never states a comparison that is false.
    let pct = gate.lastSample.someAvg10Pct
    if pct > limits.highPct:
      MemoryPressureWaitMessage & " (full " & memoryPctText(pct) & "% > " &
        memoryPctText(limits.highPct) & "%)"
    else:
      MemoryPressureWaitMessage & " (full " & memoryPctText(pct) &
        "%, opens below " & memoryPctText(limits.lowPct) & "%)"
  of mghNextRequest:
    # Written so that no sum can overflow: a max hold as long as the
    # setting allows (up to high(int64) milliseconds) is a valid "never".
    let left = max(0'i64,
      limits.maxHoldMillis - max(0'i64, nowMillis - gate.maxHoldFromMillis))
    let seconds = left div 1000'i64 +
      (if left mod 1000'i64 > 0'i64: 1'i64 else: 0'i64)
    MemoryPressureWaitMessage & " (next request in " & $seconds & "s)"
  of mghOpening:
    MemoryPressureWaitMessage & " (opened " &
      $(max(0'i64, nowMillis - gate.openedAtMillis) div 1000'i64) &
      "s ago: one grant per " & memorySecondsText(limits.openStepMillis) &
      "s)"
