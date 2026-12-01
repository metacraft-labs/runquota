## The I/O pressure signal (reprobuild-pm Build-Engine-And-Scheduler.md,
## § Resource Vectors, "I/O pressure as an admission input"): Linux's PSI
## *full* avg10 of `/proc/pressure/io`, the macOS block-storage busy share,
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

suite "PSI full avg10":

  test "the full line is read, not the some line":
    let s = parseIoPressure(psiText(91.5, 12.25))
    check s.available
    check abs(s.someAvg10Pct - 12.25) < 1e-9

  test "the CPU parser still reads the some line of the same text":
    let s = parseCpuPressure(psiText(91.5, 12.25))
    check s.available
    check abs(s.someAvg10Pct - 91.5) < 1e-9

  test "a file without a full line is unavailable, never zero":
    let s = parseIoPressure("some avg10=50.00 avg60=0.00 avg300=0.00 total=0\n")
    check not s.available
    check "full" in s.detail

  test "a malformed or out-of-range avg10 is unavailable":
    check not parseIoPressure("full avg10=abc avg60=0 avg300=0 total=0").available
    check not parseIoPressure("full avg10=101.0 avg60=0 avg300=0 total=0").available
    check not parseIoPressure("full avg60=1.0 total=0").available

suite "normalizations":

  test "Windows: busy is 100 minus idle, clamped":
    check abs(ioBusyFromIdlePct(100.0).someAvg10Pct - 0.0) < 1e-9
    check abs(ioBusyFromIdlePct(25.0).someAvg10Pct - 75.0) < 1e-9
    # PDH reports idle above 100 on some multi-spindle totals: clamp.
    check ioBusyFromIdlePct(140.0).someAvg10Pct == 0.0
    check ioBusyFromIdlePct(-5.0).someAvg10Pct == 100.0
    check not ioBusyFromIdlePct(0.0 / 0.0).available

  test "macOS: busy time over wall time, per driver, clamped":
    # Two drivers, one second of wall time: 0.9 s and 0.3 s busy is a mean
    # busy share of 60 %.
    let s = ioBusyShare(busyDeltaNanos = 1_200_000_000'u64,
      wallDeltaNanos = 1_000_000_000'u64, drivers = 2)
    check s.available
    check abs(s.someAvg10Pct - 60.0) < 1e-9
    # Overlapping requests can add up to more than the wall time.
    check ioBusyShare(5_000_000_000'u64, 1_000_000_000'u64, 1).someAvg10Pct == 100.0

  test "macOS: no interval or no driver is unavailable":
    check not ioBusyShare(1'u64, 0'u64, 1).available
    check not ioBusyShare(1'u64, 1_000'u64, 0).available

suite "the I/O gate uses the shared hysteresis":

  test "defaults are 60 and 30":
    check DefaultIoPressureHighPct == 60.0
    check DefaultIoPressureLowPct == 30.0

  test "closes above high, holds between, opens below low":
    var gate: CpuPressureGate
    gate.observe(parseIoPressure(psiText(0, 61)), DefaultIoPressureHighPct,
      DefaultIoPressureLowPct, 1)
    check gate.closed
    gate.observe(parseIoPressure(psiText(0, 45)), DefaultIoPressureHighPct,
      DefaultIoPressureLowPct, 600)
    check gate.closed
    gate.observe(parseIoPressure(psiText(0, 29)), DefaultIoPressureHighPct,
      DefaultIoPressureLowPct, 1200)
    check not gate.closed

suite "the reader":

  test "an override file is read as PSI text on every platform":
    let (file, path) = createTempFile("rq-io-psi", ".txt")
    file.write(psiText(3.0, 77.5))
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
    test "Linux: the native reading is the kernel's full avg10":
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
