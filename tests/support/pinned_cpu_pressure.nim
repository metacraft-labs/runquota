## A PINNED CPU PRESSURE INPUT FOR EVERY `runquotad` A TEST OR BENCHMARK
## STARTS.
##
## WHY. The daemon's CPU pressure gate holds reclaimed admission and widening
## while the host's CPU pressure is high (`runquota_daemon/cpu_pressure`): the
## *some* `avg10` of `/proc/pressure/cpu` on Linux, a run queue estimated from
## `getloadavg(3)` on macOS, and the PDH `Processor Queue Length` counter on
## Windows. A daemon a test starts without pinning that input reads the
## shared host's real signal, so the test passes or fails with whatever else
## the host is running. The rule this module serves: every test and benchmark
## that starts a daemon pins the input with `--cpu-pressure-file`, so none
## reads the host. `tests/unit/t_tests_pin_cpu_pressure` holds the rule.
##
## WHAT IT PINS. A file in `/proc/pressure/cpu`'s format whose readings are
## all zero ("no pressure": the gate stays open). A `--cpu-pressure-file`
## override is read as that text on every platform
## (`cpu_pressure.readCpuPressure`), so the same pin works on Linux, macOS and
## Windows. A test about the gate passes its own `--cpu-pressure-file` AFTER
## these arguments; the daemon keeps the last value it is given.
##
## The format: https://docs.kernel.org/accounting/psi.html
##
## No mocks: this writes an ordinary file the real daemon reads through its
## supported override.

import std/[exitprocs, os]

const
  ZeroCpuPressure* = "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"
    ## PSI text with every reading zero: no CPU pressure.
  PinnedCpuPressureName* = "pinned-cpu-pressure"
    ## The file's name inside the directory it is written to.

proc writeZeroCpuPressure*(dir: string): string =
  ## Writes the zero-pressure file into `dir` (created if missing) and
  ## returns its path. The write goes through a staging file and a rename,
  ## so a daemon already reading an earlier copy never sees a partial one.
  createDir(dir)
  result = dir / PinnedCpuPressureName
  let staging = result & "." & $getCurrentProcessId() & ".tmp"
  writeFile(staging, ZeroCpuPressure)
  moveFile(staging, result)

proc pinnedCpuPressureArgs*(dir: string): seq[string] =
  ## The `--cpu-pressure-file <path>` pair for a daemon, with the
  ## zero-pressure file written into `dir` (normally the test's scratch
  ## directory, so it goes away with it).
  @["--cpu-pressure-file", writeZeroCpuPressure(dir)]

var ownTempDirRegistered = false
  ## Whether the no-argument form has arranged to remove its directory.

proc pinnedCpuPressureArgs*(): seq[string] =
  ## The same pair for a caller with no scratch directory of its own: the
  ## file goes into a directory under the system temp directory named for
  ## this process, so concurrent runs never share or rewrite one. NO
  ## RESIDUE: the directory is removed when the process exits normally
  ## (`addExitProc`); a run killed outright leaves this one small directory.
  let dir = getTempDir() / ("runquota-pinned-cpu-" & $getCurrentProcessId())
  if not ownTempDirRegistered:
    ownTempDirRegistered = true
    addExitProc(proc () =
      try: removeDir(dir)
      except OSError: discard)
  pinnedCpuPressureArgs(dir)
