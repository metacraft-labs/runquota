## zstd for the fleet hub: one frame a host sent, decompressed into a file
## with the decompressed limit enforced while decompressing (Fleet-Store
## § The hub's ingest, step 2, and the wire contract).
##
## The streaming API is used so that the limit holds whatever the frame
## claims about its own size: a frame header's content size is the sender's
## claim, and a small frame can expand to any size. Decompression stops as
## soon as more than `limit` bytes would be written.
## https://facebook.github.io/zstd/zstd_manual.html (streaming
## decompression, `ZSTD_decompressStream`).
##
## Linked against the system's libzstd (`-lzstd`); the hub's Nix package and
## its dev shell provide it.

{.passl: "-lzstd".}

type
  ZstdOutcome* = enum
    zsOk = "ok"
    zsTooLarge = "too-large"
    zsMalformed = "malformed"

  ZstdInBuffer {.importc: "ZSTD_inBuffer", header: "<zstd.h>".} = object
    src: pointer
    size: csize_t
    pos: csize_t

  ZstdOutBuffer {.importc: "ZSTD_outBuffer", header: "<zstd.h>".} = object
    dst: pointer
    size: csize_t
    pos: csize_t

  DStream = pointer

proc zstdCreateDStream(): DStream {.importc: "ZSTD_createDStream",
  header: "<zstd.h>".}
proc zstdFreeDStream(stream: DStream): csize_t {.importc: "ZSTD_freeDStream",
  header: "<zstd.h>", discardable.}
proc zstdInitDStream(stream: DStream): csize_t {.importc: "ZSTD_initDStream",
  header: "<zstd.h>".}
proc zstdDecompressStream(stream: DStream; output: ptr ZstdOutBuffer;
                          input: ptr ZstdInBuffer): csize_t
  {.importc: "ZSTD_decompressStream", header: "<zstd.h>".}
proc zstdDStreamOutSize(): csize_t {.importc: "ZSTD_DStreamOutSize",
  header: "<zstd.h>".}
proc zstdIsError(code: csize_t): cuint {.importc: "ZSTD_isError",
  header: "<zstd.h>".}
proc zstdCompressBound(size: csize_t): csize_t {.importc: "ZSTD_compressBound",
  header: "<zstd.h>".}
proc zstdCompress(dst: pointer; capacity: csize_t; src: pointer;
                  size: csize_t; level: cint): csize_t
  {.importc: "ZSTD_compress", header: "<zstd.h>".}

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
