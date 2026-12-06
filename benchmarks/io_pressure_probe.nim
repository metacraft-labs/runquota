## Print the I/O pressure signal the daemon's I/O gate reads, once a second,
## so its scale can be measured on a host (idle, then under a saturating
## load) with exactly the daemon's own reader (`runquota_daemon/io_pressure`).
##
##   nim c -d:release --threads:on -o:build/bin/io_pressure_probe \
##     benchmarks/io_pressure_probe.nim
##   build/bin/io_pressure_probe [SECONDS] [PSI-FILE]
##
## Each line: seconds since start, then the 0..100 reading (or why it is
## unavailable). On macOS and Windows the first reading only takes the
## baseline. On Linux the default reads `/proc/pressure/io`'s
## `LinuxIoPressureLine` line.

import std/[os, strutils, times]

import runquota_daemon/io_pressure

proc main() =
  let seconds = if paramCount() >= 1: parseInt(paramStr(1)) else: 60
  let path = if paramCount() >= 2: paramStr(2) else: DefaultIoPressureFile
  var reader = initIoPressureReader(path)
  defer: reader.close()
  let start = epochTime()
  for _ in 0 .. seconds:
    let sample = reader.read()
    let elapsed = formatFloat(epochTime() - start, ffDecimal, 1)
    if sample.available:
      echo elapsed, "\t", formatFloat(sample.someAvg10Pct, ffDecimal, 1)
    else:
      echo elapsed, "\tunavailable: ", sample.detail
    sleep(1000)

main()
