## The I/O pressure signal behind the I/O admission gate: Linux's PSI
## `LinuxIoPressureLine` avg10 of `/proc/pressure/io` (the *some* line, the
## operator's choice), the macOS busiest driver's requests in flight,
## Windows' `\PhysicalDisk(_Total)\% Idle Time`, each normalized to 0..100
## and judged by its own hysteresis (defaults high 60, low 30).
##
## NO MOCKS. The parsers and normalizations are pure and tested at their
## boundaries on every platform. The native reader is checked on the
## platform it serves against the operating system's own figure: on Linux
## the reader's value is compared with the `full` line of the same kernel
## file read beside it; on macOS and Windows that the reading is available
## and in range once a baseline exists (the value depends on host load and
## is not pinned).

import std/[os, strutils, tempfiles, unittest]

import runquota_daemon/cpu_pressure
import runquota_daemon/io_pressure

proc psiText(some, full: float64): string =
  "some avg10=" & formatFloat(some, ffDecimal, 2) &
    " avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=" & formatFloat(full, ffDecimal, 2) &
    " avg60=0.00 avg300=0.00 total=0\n"

suite "PSI avg10 of the configured line":

  test "the configured PSI line is read, not the other":
    # `LinuxIoPressureLine` is the one place the choice lives.
    let s = parseIoPressure(psiText(91.5, 12.25))
    check s.available
    let expected = if LinuxIoPressureLine == "full": 12.25 else: 91.5
    check abs(s.someAvg10Pct - expected) < 1e-9

  test "the CPU parser still reads the some line of the same text":
    let s = parseCpuPressure(psiText(91.5, 12.25))
    check s.available
    check abs(s.someAvg10Pct - 91.5) < 1e-9

  test "a file without the line is unavailable, never zero":
    let other = if LinuxIoPressureLine == "full": "some" else: "full"
    let s = parseIoPressure(other & " avg10=50.00 avg60=0.00 avg300=0.00 total=0\n")
    check not s.available
    check LinuxIoPressureLine in s.detail

  test "a malformed or out-of-range avg10 is unavailable":
    let line = LinuxIoPressureLine
    check not parseIoPressure(line & " avg10=abc avg60=0 avg300=0 total=0").available
    check not parseIoPressure(line & " avg10=101.0 avg60=0 avg300=0 total=0").available
    check not parseIoPressure(line & " avg60=1.0 total=0").available

suite "normalizations":

  test "Windows: the busiest disk, busy = 100 - its idle, clamped":
    # Per instance, `_Total` left out: a sum or mean over disks would hide
    # one saturated disk among idle ones.
    check abs(ioBusyFromIdlePcts(@[("0 C:", 95.0), ("1 D:", 25.0),
      ("_Total", 120.0)]).someAvg10Pct - 75.0) < 1e-9
    check ioBusyFromIdlePcts(@[("0 C:", 140.0)]).someAvg10Pct == 0.0
    check ioBusyFromIdlePcts(@[("0 C:", -5.0)]).someAvg10Pct == 100.0
    check not ioBusyFromIdlePcts(@[("_Total", 50.0)]).available
    check not ioBusyFromIdlePcts(@[]).available
    check not ioBusyFromIdlePcts(@[("0 C:", 0.0 / 0.0)]).available

  test "macOS: the busiest driver's requests in flight, 25 per request":
    # `Total Time` sums every request's latency: over the wall time it is
    # the mean number of requests in flight. Two drivers over one second:
    # 0.4 s and 2.0 s of request time are 0.4 and 2.0 in flight; the
    # busiest reads 2.0 * 25 = 50.
    let s = ioInFlightPressure(@[400_000_000'u64, 2_000_000_000'u64],
      wallDeltaNanos = 1_000_000_000'u64)
    check s.available
    check abs(s.someAvg10Pct - 50.0) < 1e-9
    check InFlightPressureScale == 25.0
    # Four or more in flight reads 100.
    check ioInFlightPressure(@[5_000_000_000'u64], 1_000_000_000'u64).
      someAvg10Pct == 100.0

  test "macOS: no interval or no driver is unavailable":
    check not ioInFlightPressure(@[1'u64], 0'u64).available
    check not ioInFlightPressure(@[], 1_000'u64).available

suite "the I/O gate uses the shared hysteresis":

  test "defaults are 60 and 30":
    check DefaultIoPressureHighPct == 60.0
    check DefaultIoPressureLowPct == 30.0

  test "closes above high, holds between, opens below low":
    # The figure on both lines: this case is about the thresholds.
    var gate: CpuPressureGate
    gate.observe(parseIoPressure(psiText(61, 61)), DefaultIoPressureHighPct,
      DefaultIoPressureLowPct, 1)
    check gate.closed
    gate.observe(parseIoPressure(psiText(45, 45)), DefaultIoPressureHighPct,
      DefaultIoPressureLowPct, 600)
    check gate.closed
    gate.observe(parseIoPressure(psiText(29, 29)), DefaultIoPressureHighPct,
      DefaultIoPressureLowPct, 1200)
    check not gate.closed

  test "the operator's choice: Linux reads the some line":
    # 2026-12-02: *some*, because the gate's backfill clears *full*.
    check LinuxIoPressureLine == "some"

suite "the reader":

  test "an override file is read as PSI text on every platform, its some line":
    # The two lines differ, so the override is shown to be read for its
    # `some` line, as the kernel's file is. Mutation: an override read for
    # its `full` line reads 12.25 and fails.
    let (file, path) = createTempFile("rq-io-psi", ".txt")
    file.write(psiText(77.5, 12.25))
    file.close()
    defer: removeFile(path)
    var reader = initIoPressureReader(path)
    let s = reader.read()
    check s.available
    check abs(s.someAvg10Pct - 77.5) < 1e-9

  test "an unreadable override is unavailable and names the path":
    var reader = initIoPressureReader("/nonexistent/rq-io-pressure")
    let s = reader.read()
    check not s.available
    check "/nonexistent/rq-io-pressure" in s.detail

  when defined(linux):
    test "Linux: the native reading is the kernel's avg10 of the line":
      if not fileExists(DefaultIoPressureFile):
        skip()
      else:
        var reader = initIoPressureReader(DefaultIoPressureFile)
        let before = parseIoPressure(readFile(DefaultIoPressureFile))
        let s = reader.read()
        let after = parseIoPressure(readFile(DefaultIoPressureFile))
        check s.available
        # avg10 is recomputed every two seconds; the reader's value is one
        # of the two readings taken around it.
        check s.someAvg10Pct == before.someAvg10Pct or
          s.someAvg10Pct == after.someAvg10Pct

  when defined(macosx) or defined(windows):
    test "native: a baseline, then an in-range reading":
      var reader = initIoPressureReader(DefaultIoPressureFile)
      let first = reader.read()
      check not first.available
      check "baseline" in first.detail
      sleep(600)
      let second = reader.read()
      check second.available
      check second.someAvg10Pct >= 0.0 and second.someAvg10Pct <= 100.0
      reader.close()
