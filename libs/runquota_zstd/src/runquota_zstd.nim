## zstd for RunQuota: one frame decompressed into a file with a limit
## enforced while decompressing (the fleet hub's ingest), and one frame made
## from a string (the fleet shipper). Shared by both, so the two ends speak
## the same zstd.
##
## THE LIBRARY IS COMPILED IN. zstd's own C sources are vendored here, at a
## pinned release (``runquota_zstd/vendor/zstd/VENDORED.md``), and compiled
## into whatever links this module, so no platform needs a ``libzstd`` at
## build time or at run time. RunQuota otherwise links no C library at
## build time (SQLite is loaded at run time), and Windows has no system
## zstd. Only the format's compression and decompression are built: no
## dictionary builder, no legacy formats, no multithreading, and no
## assembly (``ZSTD_DISABLE_ASM``), so every platform's C compiler builds
## the same code.
##
## The streaming API is used so that the decompression limit holds
## whatever the frame claims about its own size: a frame header's content
## size is the sender's claim, and a small frame can expand to any size.
## Decompression stops as soon as more than `limit` bytes would be written.
## https://facebook.github.io/zstd/zstd_manual.html (streaming
## decompression, `ZSTD_decompressStream`).

import std/strutils

const
  # Built with "/" rather than `/` or `parentDir`, which use the TARGET's
  # separator: a `--os:windows` check on a POSIX host would look for
  # backslash-joined paths there. Every C compiler RunQuota uses accepts "/"
  # on Windows.
  here = currentSourcePath()
  zstdDir = here[0 ..< max(here.rfind('/'), here.rfind('\\'))] &
    "/runquota_zstd/vendor/zstd/lib"
  zstdHeader = zstdDir & "/zstd.h"

# No `-I`: the vendored sources include one another by relative path, and
# the imported header is named by its full path, so no include directory is
# needed (and none with a space in it can break a build).
{.passc: "-DZSTD_DISABLE_ASM".}
{.compile: zstdDir & "/common/debug.c".}
{.compile: zstdDir & "/common/entropy_common.c".}
{.compile: zstdDir & "/common/error_private.c".}
{.compile: zstdDir & "/common/fse_decompress.c".}
{.compile: zstdDir & "/common/pool.c".}
{.compile: zstdDir & "/common/threading.c".}
{.compile: zstdDir & "/common/xxhash.c".}
{.compile: zstdDir & "/common/zstd_common.c".}
{.compile: zstdDir & "/compress/fse_compress.c".}
{.compile: zstdDir & "/compress/hist.c".}
{.compile: zstdDir & "/compress/huf_compress.c".}
{.compile: zstdDir & "/compress/zstd_compress.c".}
{.compile: zstdDir & "/compress/zstd_compress_literals.c".}
{.compile: zstdDir & "/compress/zstd_compress_sequences.c".}
{.compile: zstdDir & "/compress/zstd_compress_superblock.c".}
{.compile: zstdDir & "/compress/zstd_double_fast.c".}
{.compile: zstdDir & "/compress/zstd_fast.c".}
{.compile: zstdDir & "/compress/zstd_lazy.c".}
{.compile: zstdDir & "/compress/zstd_ldm.c".}
{.compile: zstdDir & "/compress/zstd_opt.c".}
{.compile: zstdDir & "/compress/zstd_preSplit.c".}
{.compile: zstdDir & "/compress/zstdmt_compress.c".}
{.compile: zstdDir & "/decompress/huf_decompress.c".}
{.compile: zstdDir & "/decompress/zstd_ddict.c".}
{.compile: zstdDir & "/decompress/zstd_decompress.c".}
{.compile: zstdDir & "/decompress/zstd_decompress_block.c".}

type
  ZstdOutcome* = enum
    zsOk = "ok"
    zsTooLarge = "too-large"
    zsMalformed = "malformed"

  ZstdInBuffer {.importc: "ZSTD_inBuffer", header: zstdHeader.} = object
    src: pointer
    size: csize_t
    pos: csize_t

  ZstdOutBuffer {.importc: "ZSTD_outBuffer", header: zstdHeader.} = object
    dst: pointer
    size: csize_t
    pos: csize_t

  DStream = pointer

proc zstdCreateDStream(): DStream {.importc: "ZSTD_createDStream",
  header: zstdHeader.}
proc zstdFreeDStream(stream: DStream): csize_t {.importc: "ZSTD_freeDStream",
  header: zstdHeader, discardable.}
proc zstdInitDStream(stream: DStream): csize_t {.importc: "ZSTD_initDStream",
  header: zstdHeader.}
proc zstdDecompressStream(stream: DStream; output: ptr ZstdOutBuffer;
                          input: ptr ZstdInBuffer): csize_t
  {.importc: "ZSTD_decompressStream", header: zstdHeader.}
proc zstdDStreamOutSize(): csize_t {.importc: "ZSTD_DStreamOutSize",
  header: zstdHeader.}
proc zstdIsError(code: csize_t): cuint {.importc: "ZSTD_isError",
  header: zstdHeader.}
proc zstdCompressBound(size: csize_t): csize_t {.importc: "ZSTD_compressBound",
  header: zstdHeader.}
proc zstdCompress(dst: pointer; capacity: csize_t; src: pointer;
                  size: csize_t; level: cint): csize_t
  {.importc: "ZSTD_compress", header: zstdHeader.}

proc decompressToFile*(frame, path: string; limit: int64;
                       written: var int64): ZstdOutcome =
  ## Decompresses `frame`, which must be exactly one complete zstd frame,
  ## into a new file at `path`, writing at most `limit` bytes. `written` is
  ## what was written. Never raises. A file that cannot be created or
  ## written is reported as `zsMalformed` too; the caller's scratch
  ## directory is its own, so that is not expected.
  written = 0
  if frame.len == 0:
    return zsMalformed
  let stream = zstdCreateDStream()
  if stream.isNil:
    return zsMalformed
  defer: zstdFreeDStream(stream)
  if zstdIsError(zstdInitDStream(stream)) != 0:
    return zsMalformed
  var file: File
  if not open(file, path, fmWrite):
    return zsMalformed
  defer: file.close()
  var chunk = newString(int(zstdDStreamOutSize()))
  var input = ZstdInBuffer(src: unsafeAddr frame[0], size: csize_t(frame.len),
    pos: 0)
  var frameEnded = false
  while true:
    var output = ZstdOutBuffer(dst: addr chunk[0], size: csize_t(chunk.len),
      pos: 0)
    let hint = zstdDecompressStream(stream, addr output, addr input)
    if zstdIsError(hint) != 0:
      return zsMalformed
    if output.pos > 0:
      if written + int64(output.pos) > limit:
        # Write only up to the limit, so the file never holds more.
        let room = int(limit - written)
        if room > 0:
          discard file.writeBuffer(addr chunk[0], room)
          written += int64(room)
        return zsTooLarge
      if file.writeBuffer(addr chunk[0], int(output.pos)) != int(output.pos):
        return zsMalformed
      written += int64(output.pos)
    if hint == 0:
      # The frame is complete and flushed.
      frameEnded = true
      break
    if input.pos == input.size and output.pos < output.size:
      # All input consumed and nothing more to flush: the frame is cut.
      break
  if not frameEnded or input.pos != input.size:
    return zsMalformed
  zsOk

proc compressZstd*(data: string; level = 3): string =
  ## One frame holding `data` (the tests', and later the shipper's).
  result = newString(int(zstdCompressBound(csize_t(data.len))))
  let n = zstdCompress(addr result[0], csize_t(result.len),
    (if data.len > 0: unsafeAddr data[0] else: nil), csize_t(data.len),
    cint(level))
  if zstdIsError(n) != 0:
    raise newException(ValueError, "zstd compression failed")
  result.setLen(int(n))
