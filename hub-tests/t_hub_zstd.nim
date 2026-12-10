## The hub decompresses what a host sends into a file, and stops at the
## decompressed limit: a small body can expand to any size (a zstd frame of
## zeros), so the limit is enforced while decompressing, never after
## (Fleet-Store § The hub's ingest, step 2; the wire contract).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A frame round-trips byte for byte, at and below the limit. THE
##   POSITIVE CONTROL.
## * One byte over the limit is `zsTooLarge`, and a frame of 64 MiB of zeros
##   under a 1 MiB limit stops with at most the limit written. Mutations:
##   the limit checked after decompressing; the bound ignored.
## * Garbage, an empty body, a truncated frame and two frames are
##   `zsMalformed`. Mutations: trailing input ignored; the end of the frame
##   not required.
##
## NO MOCKS: the zstd library the hub links.

import std/[os, tempfiles, unittest]

import runquota_fleet_hub/zstd

suite "bounded zstd decompression":
  var dir = ""
  setup:
    dir = createTempDir("rq_hub_zstd_", "")
  teardown:
    removeDir(dir)

  proc payload(n: int): string =
    for i in 0 ..< n:
      result.add(char((i * 7919 + i div 13) mod 256))

  test "a frame round-trips byte for byte, at and below the limit":
    let data = payload(300_000)
    let frame = compressZstd(data)
    check frame.len < data.len * 2
    var written = 0'i64
    check decompressToFile(frame, dir / "a", data.len, written) == zsOk
    check written == data.len
    check readFile(dir / "a") == data
    check decompressToFile(frame, dir / "b", data.len * 2, written) == zsOk
    check readFile(dir / "b") == data
    check decompressToFile(compressZstd(""), dir / "e", 10, written) == zsOk
    check written == 0

  test "over the limit is refused while decompressing":
    let data = payload(300_000)
    var written = 0'i64
    check decompressToFile(compressZstd(data), dir / "a", data.len - 1,
      written) == zsTooLarge
    var zeros = newString(64 * 1024 * 1024)
    let bomb = compressZstd(zeros)
    zeros = ""
    check bomb.len < 1024 * 1024
    check decompressToFile(bomb, dir / "bomb", 1024 * 1024, written) ==
      zsTooLarge
    check written <= 1024 * 1024
    check getFileSize(dir / "bomb") <= 1024 * 1024

  test "garbage, nothing, a truncated frame and two frames are malformed":
    let frame = compressZstd(payload(100_000))
    var written = 0'i64
    for (name, body) in [
        ("garbage", "this is not a zstd frame at all, not even close"),
        ("empty", ""),
        ("truncated", frame[0 ..< frame.len - 5]),
        ("two frames", frame & frame)]:
      checkpoint name
      check decompressToFile(body, dir / name, 10_000_000, written) ==
        zsMalformed
