## A Windows pipe name is bounded in UTF-16 code units, not in bytes.
##
## RAN ON: every host. The bound is the name's own, so `classEndpointProblem`
## and `connectEndpoint`'s length check apply it on every platform (a
## `\\.\pipe\` endpoint on a POSIX host fails its open later, for another
## reason), and this file needs no daemon and no Windows.
##
## `CreateNamedPipeW` and `CreateFileW` take the name as UTF-16, and "the
## entire pipe name string can be up to 256 characters long" counts its
## WCHARs:
## https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-createnamedpipea
## Nim strings are UTF-8, so `path.len` counts bytes: a name of 200 Cyrillic
## letters (two bytes each in UTF-8, one code unit each in UTF-16) is 409
## bytes but 209 UTF-16 code units, and Windows accepts it. A character
## outside the Basic Multilingual Plane is four bytes in UTF-8 and a
## surrogate pair, two code units, in UTF-16.
##
## Each case names the mutation that fails it:
##
## * the Cyrillic name is accepted by both checks -- counting bytes
##   (`path.len`, as before) refuses it;
## * at the bound in two-byte characters a name is accepted and one more is
##   refused, naming its length in code units -- counting bytes refuses the
##   first; counting nothing refuses neither;
## * at the bound in surrogate pairs likewise -- counting each pair as one
##   (counting runes, not code units) accepts the overlong name;
## * a `\\?\pipe\` name is bounded the same way, and the refusal says so --
##   a message naming only `\\.\pipe\` fails it;
## * malformed UTF-8 counts as the code units `newWideCString` makes of it,
##   because that conversion is what hands the name to `CreateNamedPipeW`
##   and `CreateFileW`. `std/unicode.runes` decodes malformed input
##   differently (a five-byte `F8` sequence is 2 runes there and 5 code
##   units in the wide string), so counting its runes fails these cases,
##   and a name near the bound that only that miscount lets through is
##   accepted by it.
##
## No mocks: the real checks the client and the daemon call, and the real
## standard-library conversion they pass the name through.

import std/[strutils, unittest, widestrs]
import runquota_ipc

const
  dotPrefix = "\\\\.\\pipe\\"
  questionPrefix = "\\\\?\\pipe\\"
  cyrillic = "ж"       # Ж: 2 bytes in UTF-8, 1 UTF-16 code unit
  supplementary = "\u{1D11E}" # 𝄞: 4 bytes in UTF-8, 2 UTF-16 code units

proc repeated(text: string; count: int): string =
  for _ in 0 ..< count:
    result.add text

proc lengthRefusal(name: string): string =
  ## What `connectEndpoint` raised for `name` when it was a length refusal
  ## (`EndpointPathTooLongError`), else "".
  try:
    discard connectEndpoint(Endpoint(kind: endpointNamedPipe, path: name))
  except EndpointPathTooLongError as error:
    return error.msg
  except CatchableError:
    discard
  ""

suite "a pipe name is bounded in UTF-16 code units":
  test "200 Cyrillic letters fit, though their UTF-8 is 409 bytes":
    let name = dotPrefix & repeated(cyrillic, 200)
    check name.len == 409
    check classEndpointProblem(name, endpointNamedPipe) == ""
    check lengthRefusal(name) == ""

  test "the bound in two-byte characters, and one past it":
    let atBound = dotPrefix & repeated(cyrillic, windowsPipeNameLimit -
      dotPrefix.len)
    let pastBound = atBound & cyrillic
    check classEndpointProblem(atBound, endpointNamedPipe) == ""
    check lengthRefusal(atBound) == ""
    let problem = classEndpointProblem(pastBound, endpointNamedPipe)
    checkpoint problem
    check problem.len > 0
    check "257 UTF-16" in problem
    let refusal = lengthRefusal(pastBound)
    checkpoint refusal
    check "257 UTF-16" in refusal

  test "a character outside the BMP counts as its surrogate pair":
    # 9 + 2 * 123 = 255, then one ASCII letter: 256, the bound.
    let atBound = dotPrefix & "a" & repeated(supplementary, 123)
    # 9 + 2 * 124 = 257: 133 runes, but 257 code units.
    let pastBound = dotPrefix & repeated(supplementary, 124)
    check classEndpointProblem(atBound, endpointNamedPipe) == ""
    check lengthRefusal(atBound) == ""
    check classEndpointProblem(pastBound, endpointNamedPipe) != ""
    check lengthRefusal(pastBound) != ""

  test "a \\\\?\\pipe\\ name is bounded alike, and the refusal names both prefixes":
    let atBound = questionPrefix & repeated(cyrillic, windowsPipeNameLimit -
      questionPrefix.len)
    check lengthRefusal(atBound) == ""
    let refusal = lengthRefusal(atBound & "x")
    checkpoint refusal
    check refusal.len > 0
    check questionPrefix in refusal
    check dotPrefix in refusal
    let problem = classEndpointProblem(atBound & "x", endpointNamedPipe)
    checkpoint problem
    check questionPrefix in problem

proc wideUnits(name: string): int =
  ## The code units `newWideCString` produces for `name`, read off its
  ## output up to the terminating NUL: what `CreateNamedPipeW` receives.
  ## Independent of `pipeNameLength`'s implementation on purpose.
  let wide = newWideCString(name)
  while int16(wide[result]) != 0'i16:
    inc result

suite "malformed UTF-8 counts as the wide conversion makes it":
  const
    fiveByteLead = "\xF8\x88\x80\x80\x80"   # F8: no UTF-8 lead at all
    sixByteLead = "\xFC\x84\x80\x80\x80\x80" # FC: likewise
    outOfRangeLead = "\xF5\x80\x80\x80"     # F5-F7: beyond U+10FFFF
    truncatedFourByte = "\xF0\x9D"          # a 4-byte lead cut short
    loneSurrogate = "\xED\xA0\x80"          # U+D800 encoded directly

  test "each malformed sequence counts the units newWideCString makes":
    # The expected numbers are std/widestrs' decoding, spelled out: an
    # F8/FC lead and each following byte are one U+FFFD apiece; an F5-F7
    # lead is decoded as four bytes to a value past U+10FFFF, one U+FFFD.
    check wideUnits(fiveByteLead) == 5
    check wideUnits(sixByteLead) == 6
    check wideUnits(outOfRangeLead) == 1
    for sample in [fiveByteLead, sixByteLead, outOfRangeLead,
                   truncatedFourByte, loneSurrogate,
                   "\xC3", "\xC3\x28", "\x80\x80", "a\xE2\x82"]:
      checkpoint "sample " & sample.toHex
      check pipeNameLength(sample) == wideUnits(sample)
      check pipeNameLength(dotPrefix & sample & "z") ==
        wideUnits(dotPrefix & sample & "z")

  test "every short byte sequence counts as newWideCString counts it":
    # All 1- and 2-byte strings over a byte set that covers every lead
    # class std/widestrs distinguishes, and continuation bytes.
    const interesting = [0x41, 0x7F, 0x80, 0xBF, 0xC2, 0xDF, 0xE0, 0xED,
                         0xEF, 0xF0, 0xF4, 0xF5, 0xF7, 0xF8, 0xFB, 0xFC,
                         0xFE, 0xFF]
    var mismatches = 0
    for a in interesting:
      for b in interesting:
        for sample in [$char(a), $char(a) & $char(b),
                       $char(a) & $char(b) & "\x80\x80\x80"]:
          if pipeNameLength(sample) != wideUnits(sample):
            inc mismatches
            checkpoint "mismatch on " & sample.toHex
    check mismatches == 0

  test "a name that only fits by miscounting malformed bytes is refused":
    # 9 + 245 + 5 = 259 code units as Windows receives it; counting
    # std/unicode runes makes it 9 + 245 + 2 = 256, which fits.
    let name = dotPrefix & repeated("a", windowsPipeNameLimit -
      dotPrefix.len - 2) & fiveByteLead
    check wideUnits(name) == 259
    check pipeNameLength(name) == 259
    let problem = classEndpointProblem(name, endpointNamedPipe)
    checkpoint problem
    check "259 UTF-16" in problem
    let refusal = lengthRefusal(name)
    checkpoint refusal
    check "259 UTF-16" in refusal
