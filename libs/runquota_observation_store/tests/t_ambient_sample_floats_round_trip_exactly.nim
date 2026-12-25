## An ambient sample's REAL figures come back from the store as the very
## doubles that were written, on every platform and every SQLite build.
##
## ## The defect this exists to catch
##
## The tests that pin `self_cpu_pct` to "EXACTLY the declared sum"
## (`t_ambient_sample_atomicity`, `t_ambient_load_attribution`) failed on
## Windows by one unit in the last place, and only there: `0.95` read back
## where `0.9500000000000001` was written, `409.99999999999994` where
## `410.0` was. The second is a sum of four exactly representable terms
## (7.5, 2.25, 0.25, 400.0), so no summation order can produce it: the
## figure was changed on its way OUT of the store. The reader rendered each
## REAL as decimal text inside SQL (`printf('%!.17g', …)`) and parsed it
## back, and how exact SQLite's rendering is depends on the library build.
## On Windows the library is the system's `winsqlite3.dll`.
##
## The read is now exact by construction: the figures are selected as
## columns of their own, still REAL, and the reader writes each one as its
## 64 bits (`exactFloats`, `floatBitsText`). No decimal conversion happens
## anywhere between the bound write and the read.
##
## ## What is guarded
##
## * Every figure of a sample written with awkward doubles reads back
##   bit for bit (`cast[uint64]`, so `==` cannot hide a difference).
##   Mutation: a bits text one bit off fails it on every platform and every
##   SQLite build. Mutation: the reader ignoring `exactFloats` returns
##   SQLite's own decimal text, which `decodeFloat` refuses; whether that
##   text was exact depends on the library build, and nothing here relies
##   on it. Mutation: rendering through `printf('%!.17g', …)` and parsing
##   decimals again passes this case on a library whose rendering is exact,
##   and fails it where the original defect did.
## * The SQLite version the store loaded is printed, so a run on Windows
##   names the build it measured.
## * The bits text itself round-trips, refuses what it did not write, and
##   `decodeFloat` takes an integer field exactly.
##
## ## NO MOCKS
##
## A real store file in a temporary directory, written and read through the
## store's own API and the in-process SQLite library.

import std/[options, os, strutils, tempfiles, unittest]
import runquota_core/sqlite_inproc
import runquota_observation_store
import runquota_observation_store/sqlite_cli

const Awkward = [
  0.9500000000000001, 409.99999999999994, 410.0, 0.1 + 0.2,
  0.9099999999999999, 5e-324, 2.2250738585072014e-308,
  1.7976931348623157e308, 123456.78901234567, 1.0 / 3.0]

proc bits(value: float64): uint64 = cast[uint64](value)

suite "an ambient sample's REAL figures round-trip exactly":

  test "every figure reads back bit for bit":
    let dir = createTempDir("runquota_ambient_floats_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "observations.sqlite")
    check store.captureEnabled
    let version = querySqlite(dir / "observations.sqlite",
      "select sqlite_version()", [])
    echo "  sqlite_version: ", (if version.ok: version.output.strip()
                                else: "unknown: " & version.error)
    let hostId = resolveHostIdentity(dir / "host-id").hostId
    check store.ensureHostRow(hostId, "boot-0")
    let hardwareId = store.ensureHostHardware(hostId,
      detectHardwareProfile(dir))
    check hardwareId.len > 0

    # One sample per awkward value, with the value in every REAL column and
    # its neighbours rotated in, so that no column can pass by holding the
    # same value as another.
    var written: seq[AmbientSampleRow] = @[]
    for i, value in Awkward:
      let row = AmbientSampleRow(hostId: hostId,
        sampledAtUnixMillis: 1_000 + int64(i),
        cpuBusyPct: value,
        memAvailableBytes: 1 shl 30,
        swapInRate: Awkward[(i + 1) mod Awkward.len],
        ioQueueDepth: Awkward[(i + 2) mod Awkward.len],
        loadAvg1m: Awkward[(i + 3) mod Awkward.len],
        selfCpuPct: Awkward[(i + 4) mod Awkward.len],
        selfRssBytes: 1 shl 20,
        foreignCpuPct: Awkward[(i + 5) mod Awkward.len],
        foreignRssBytes: 1 shl 21,
        hardwareId: some(hardwareId))
      check store.insertAmbientSample(row)
      written.add(row)

    let rows = store.readAmbientSamples()
    check rows.len == written.len
    for i in 0 ..< min(rows.len, written.len):
      let (got, want) = (rows[i], written[i])
      checkpoint("sample " & $i & ": wrote selfCpuPct=" & $want.selfCpuPct &
        ", read " & $got.selfCpuPct)
      check got.sampledAtUnixMillis == want.sampledAtUnixMillis
      check bits(got.cpuBusyPct) == bits(want.cpuBusyPct)
      check bits(got.swapInRate) == bits(want.swapInRate)
      check bits(got.ioQueueDepth) == bits(want.ioQueueDepth)
      check bits(got.loadAvg1m) == bits(want.loadAvg1m)
      check bits(got.selfCpuPct) == bits(want.selfCpuPct)
      check bits(got.foreignCpuPct) == bits(want.foreignCpuPct)
      check got.memAvailableBytes == want.memAvailableBytes
      check got.selfRssBytes == want.selfRssBytes
      check got.foreignRssBytes == want.foreignRssBytes
      check got.hardwareId == want.hardwareId
      check got.hostId == want.hostId

  test "the bits text round-trips and refuses what it did not write":
    for value in Awkward:
      let text = floatBitsText(value)
      check text.isFloatBitsText
      check bits(parseFloatBits(text)) == bits(value)
      check bits(decodeFloat(text)) == bits(value)
    check bits(parseFloatBits(floatBitsText(-0.0))) == bits(-0.0)
    for bad in ["", "b", "b123", "x3FEE666666666667", "b3FEE66666666666G",
                "b3FEE6666666666670", "0.95"]:
      check not bad.isFloatBitsText
      expect ValueError:
        discard parseFloatBits(bad)
    # An integer field (only an expression yields one: a REAL-affinity
    # column returns REAL) is exact as digits; anything else is refused,
    # the NULL marker included.
    check decodeFloat("410") == 410.0
    check decodeFloat("-3") == -3.0
    for bad in ["", nullMarker, "0.95", "x41"]:
      expect ValueError:
        discard decodeFloat(bad)
