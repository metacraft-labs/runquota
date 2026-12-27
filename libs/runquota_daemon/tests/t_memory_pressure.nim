## The memory pressure signal behind the memory-pressure admission gate, and
## the gate's state machine: Linux PSI memory `full` avg10, closed above
## `memory-pressure-high` at once, open below `memory-pressure-low` only
## after `memory-pressure-min-hold`, one grant per
## `memory-pressure-open-step` in the opening window, and the oldest request
## let through per `memory-pressure-max-hold` while closed.
##
## IN-PROCESS AND PURE: every time is passed in, so the decided defaults
## (40 / 15 / 30 s / 300 s / 10 s) are used as they are, with no sleep.
## The daemon's use of the gate is `t_memory_pressure_admission` (its own
## admission pass) and `tests/integration/t_memory_pressure_gate` (a real
## daemon).
##
## WHAT IS GUARDED, each case with the mutation that turns it red:
##
## * the `full` line is read, not `some`: the two lines differ in every
##   case that reads a figure. Mutation: the gate reads `some`;
## * an unreadable or malformed file is unavailable (never zero), names the
##   path, and an unavailable reading holds nothing. Mutation: treating an
##   unavailable reading as 0, or holding on it;
## * between low and high nothing changes; a dip below low before the
##   smallest closed time keeps the gate closed; a rise above high right
##   after opening closes it at once. Mutations: min-hold ignored; closing
##   waits for min-hold (or for the opening window to end);
## * the max hold lets only the oldest request through, and its window
##   starts again with that grant. Mutation: the max hold lets a request
##   that is not the oldest through, or does not restart;
## * the opening window grants one request per step, then any.
##   Mutation: the opening window is ignored, or outlives min-hold;
## * the wait lines, word for word;
## * the measurement is refused on every OS but Linux, with its
##   reason, and a high less than 10 above low is refused with its reason.
##   Mutations: accepting the measurement on macOS or Windows; comparing
##   only the order of the thresholds.

import std/[os, strutils, tempfiles, unittest]

import runquota_daemon/cpu_pressure
import runquota_daemon/memory_pressure

import ../../../tests/support/reasoned_skip

proc psiText(some, full: float64): string =
  "some avg10=" & formatFloat(some, ffDecimal, 2) &
    " avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=" & formatFloat(full, ffDecimal, 2) &
    " avg60=0.00 avg300=0.00 total=0\n"

proc reading(full: float64): CpuPressureSample =
  ## A reading whose `some` line is far from its `full` line, so a gate that
  ## read the wrong one would decide otherwise.
  parseMemoryPressure(psiText(100.0 - full, full))

const Second = 1_000'i64

let limits = defaultMemoryPressureLimits()

suite "the memory pressure signal":
  test "the decided defaults":
    check DefaultMemoryPressureHighPct == 40.0
    check DefaultMemoryPressureLowPct == 15.0
    check DefaultMemoryPressureMinHoldMillis == 30 * Second
    check DefaultMemoryPressureMaxHoldMillis == 300 * Second
    check DefaultMemoryPressureOpenStepMillis == 10 * Second
    check DefaultMemoryPressureFile == "/proc/pressure/memory"
    check MemoryPressureLine == "full"

  test "the full line is read, not the some line":
    # Mutation: reading `some` gives 91.5.
    let s = parseMemoryPressure(psiText(91.5, 12.25))
    check s.available
    check abs(s.someAvg10Pct - 12.25) < 1e-9

  test "an override file is read for its full line":
    let (file, path) = createTempFile("rq-mem-psi", ".txt")
    file.write(psiText(3.0, 66.5))
    file.close()
    defer: removeFile(path)
    let s = readMemoryPressure(path)
    check s.available
    check abs(s.someAvg10Pct - 66.5) < 1e-9

  test "no file, no full line or a bad figure is unavailable, never zero":
    let missing = readMemoryPressure("/nonexistent/rq-memory-pressure")
    check not missing.available
    check "/nonexistent/rq-memory-pressure" in missing.detail
    let noFull = parseMemoryPressure(
      "some avg10=50.00 avg60=0.00 avg300=0.00 total=0\n")
    check not noFull.available
    check "full" in noFull.detail
    check not parseMemoryPressure("full avg10=abc avg60=0 total=0").available
    check not parseMemoryPressure("full avg10=101.0 avg60=0 total=0").available

  when defined(linux):
    test "Linux: the kernel's own file, when it has one, is read":
      if not fileExists(DefaultMemoryPressureFile):
        skipBecause("this kernel has no " & DefaultMemoryPressureFile &
          " (PSI off at boot, or hidden by a container)")
      else:
        let before = parseMemoryPressure(readFile(DefaultMemoryPressureFile))
        let s = readMemoryPressure(DefaultMemoryPressureFile)
        let after = parseMemoryPressure(readFile(DefaultMemoryPressureFile))
        check s.available
        # avg10 is recomputed every two seconds: the value is one of the two
        # readings taken around it.
        check s.someAvg10Pct == before.someAvg10Pct or
          s.someAvg10Pct == after.someAvg10Pct

suite "the gate closes at once and opens only after min-hold":
  test "it starts open; above high it closes at once":
    var gate: MemoryPressureGate
    check gate.holds(limits, 0, oldest = false) == mghNone
    gate.observe(reading(40.5), limits, 1_000, unixMillis = 77)
    check gate.closed
    check gate.closedAtMillis == 1_000
    check gate.closures == 1'u64
    check gate.sinceUnixMillis == 77
    check gate.holds(limits, 1_000, oldest = false) == mghClosed

  test "hovering between low and high changes nothing, open or closed":
    var gate: MemoryPressureGate
    for (at, pct) in [(1_000'i64, 20.0), (2_000'i64, 39.9),
        (3_000'i64, 15.0), (4_000'i64, 40.0)]:
      gate.observe(reading(pct), limits, at)
      check not gate.closed
    gate.observe(reading(80.0), limits, 5_000)
    check gate.closed
    for (at, pct) in [(6_000'i64, 39.0), (40_000'i64, 15.0),
        (90_000'i64, 25.0)]:
      gate.observe(reading(pct), limits, at)
      check gate.closed
    check gate.closures == 1'u64

  test "a dip below low before min-hold keeps it closed; after it, it opens":
    # Mutation: min-hold ignored opens it at the first dip.
    var gate: MemoryPressureGate
    gate.observe(reading(80.0), limits, 0)
    gate.observe(reading(5.0), limits, 29 * Second)
    check gate.closed
    gate.observe(reading(5.0), limits, 30 * Second, unixMillis = 99)
    check not gate.closed
    check gate.opened
    check gate.openedAtMillis == 30 * Second
    check gate.sinceUnixMillis == 99

  test "a rise above high right after opening closes it at once":
    # Mutation: closing waits for min-hold, or for the opening window.
    var gate: MemoryPressureGate
    gate.observe(reading(80.0), limits, 0)
    gate.observe(reading(5.0), limits, 30 * Second)
    check not gate.closed
    gate.observe(reading(41.0), limits, 30 * Second + 1)
    check gate.closed
    check gate.closures == 2'u64
    check gate.closedAtMillis == 30 * Second + 1
    check not gate.opened
    # And it is held closed for a new min-hold from there.
    gate.observe(reading(5.0), limits, 59 * Second)
    check gate.closed
    gate.observe(reading(5.0), limits, 60 * Second + 1)
    check not gate.closed

  test "an unavailable reading leaves the state alone and holds nothing":
    var gate: MemoryPressureGate
    gate.observe(reading(80.0), limits, 0)
    gate.observe(CpuPressureSample(available: false, detail: "gone"),
      limits, 60 * Second)
    check gate.closed
    check gate.read
    check gate.holds(limits, 60 * Second, oldest = false) == mghNone
    check gate.holds(limits, 60 * Second, oldest = true) == mghNone

  test "the reading is taken at most every 500 ms":
    var gate: MemoryPressureGate
    check gate.due(0)
    gate.observe(reading(1.0), limits, 10_000)
    check not gate.due(10_499)
    check gate.due(10_500)

suite "the max hold lets the oldest request through, one per window":
  test "only the oldest, only after max-hold, and the window restarts":
    # Mutation: a max hold that lets a request that is not the oldest
    # through fails the `oldest = false` checks; one that does not restart
    # with the grant fails the last two.
    var gate: MemoryPressureGate
    gate.observe(reading(80.0), limits, 0)
    check gate.holds(limits, 299 * Second, oldest = true) == mghNextRequest
    check gate.holds(limits, 299 * Second, oldest = false) == mghClosed
    check gate.holds(limits, 300 * Second, oldest = true) == mghNone
    check gate.holds(limits, 300 * Second, oldest = false) == mghClosed
    gate.noteGrant(limits, 301 * Second)
    check gate.holds(limits, 302 * Second, oldest = true) == mghNextRequest
    check gate.holds(limits, 601 * Second, oldest = true) == mghNone

suite "the opening window: one grant per step for min-hold":
  test "one grant, then a wait of a step, then any after the window":
    # Mutation: ignoring the window grants the second request at once; a
    # window that outlives min-hold holds the last one.
    var gate: MemoryPressureGate
    gate.observe(reading(80.0), limits, 0)
    gate.observe(reading(5.0), limits, 30 * Second)
    let opened = 30 * Second
    check gate.holds(limits, opened, oldest = false) == mghNone
    gate.noteGrant(limits, opened)
    check gate.holds(limits, opened, oldest = false) == mghOpening
    check gate.holds(limits, opened + 9_999, oldest = true) == mghOpening
    check gate.holds(limits, opened + 10 * Second, oldest = false) == mghNone
    gate.noteGrant(limits, opened + 10 * Second)
    check gate.holds(limits, opened + 15 * Second, oldest = false) ==
      mghOpening
    # The window is min-hold long: past it, the step no longer applies.
    gate.noteGrant(limits, opened + 29 * Second)
    check gate.holds(limits, opened + 30 * Second, oldest = false) == mghNone

suite "the wait lines":
  test "closed, the oldest on its max hold, and the opening window":
    var gate: MemoryPressureGate
    gate.observe(reading(80.0), limits, 0)
    check gate.waitLine(limits, mghClosed, 0) ==
      "waiting on memory pressure (full 80% > 40%)"
    check gate.waitLine(limits, mghNextRequest, 0) ==
      "waiting on memory pressure (next request in 300s)"
    check gate.waitLine(limits, mghNextRequest, 250 * Second + 1) ==
      "waiting on memory pressure (next request in 50s)"
    # Still closed while the figure falls (below high, but the smallest
    # closed time has not run): the line never says "20% > 40%".
    # Mutation: printing "> high" whatever the figure.
    gate.observe(reading(20.0), limits, 5 * Second)
    check gate.closed
    check gate.waitLine(limits, mghClosed, 5 * Second) ==
      "waiting on memory pressure (full 20%, opens below 15%)"
    gate.observe(reading(12.25), limits, 30 * Second)
    gate.noteGrant(limits, 30 * Second)
    check gate.waitLine(limits, mghOpening, 34 * Second) ==
      "waiting on memory pressure (opened 4s ago: one grant per 10s)"
    var short = limits
    short.openStepMillis = 1_500
    check gate.waitLine(short, mghOpening, 30 * Second) ==
      "waiting on memory pressure (opened 0s ago: one grant per 1.5s)"
    check memoryPctText(45.5) == "45.5"
    check memoryPctText(12.25) == "12.25"
    check memoryPctText(40.0) == "40"

  test "a max hold as long as the setting allows prints, and does not overflow":
    # The setting takes up to high(int64) milliseconds, an attempt at
    # "never". Mutation: `from + maxHold - now`, which overflows and stops
    # the daemon with an OverflowDefect.
    var gate: MemoryPressureGate
    var never = limits
    never.maxHoldMillis = high(int64)
    gate.observe(reading(80.0), never, 5 * Second)
    check gate.closed
    check gate.waitLine(never, mghNextRequest, 6 * Second) ==
      "waiting on memory pressure (next request in " &
        $(high(int64) div 1000) & "s)"

suite "where and how it may be configured":
  test "the measurement is Linux's alone, with its reason":
    # Mutation: accepting it on another OS.
    check memoryPressureRefusal("linux") == ""
    for os in ["macosx", "windows", "freebsd"]:
      check memoryPressureRefusal(os) ==
        "memory pressure is read from Linux PSI only"
    check MemoryPressureLinuxOnly ==
      "memory pressure is read from Linux PSI only"

  test "high must be at least 10 above low":
    # Mutation: comparing only the order (low not above high) accepts 24/15.
    check memoryPressureThresholdProblem(40.0, 15.0) == ""
    check memoryPressureThresholdProblem(25.0, 15.0) == ""
    let narrow = memoryPressureThresholdProblem(24.0, 15.0)
    check "memory-pressure-high (24.0) is less than 10.0 above " &
      "memory-pressure-low (15.0)" in narrow
    check memoryPressureThresholdProblem(10.0, 15.0).len > 0
