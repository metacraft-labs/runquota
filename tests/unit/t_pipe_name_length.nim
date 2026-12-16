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
##   differently (a five-byte `F8` sequence is one rune there, counted as 2
##   units, and 5 code units in the wide string), so counting its runes
##   fails these cases, and a name near the bound that only that miscount
##   lets through is accepted by it;
## * a name whose wide conversion holds a NUL code unit is refused by both
##   checks, naming the NUL. The W API reads the name only up to that NUL,
##   so it would open a different, shorter pipe than the one every message
##   names, and two endpoints sharing a prefix before the NUL would meet on
##   one pipe. That covers a NUL byte, and the overlong encodings
##   `C0 80`, `E0 80 80` and `F0 80 80 80`, which std/widestrs decodes to
##   U+0000 as well. Counting only up to the NUL (as before) measured the
##   reviewer's probe `\\.\pipe\abc` NUL + 400 `x` as 12 units and accepted
##   it; that fails every case of the NUL suite.
##
## No mocks: the real checks the client and the daemon call, and the real
## standard-library conversion they pass the name through.

import std/[strutils, unittest, widestrs]
import runquota_client
import runquota_ipc

const
  dotPrefix = "\\\\.\\pipe\\"
  questionPrefix = "\\\\?\\pipe\\"
  cyrillic = "ж"             # Ж: 2 bytes in UTF-8, 1 UTF-16 code unit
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

const settled = "\x80\x80\x80z"
  ## A tail after which `z` is decoded on its own and is the last unit the
  ## conversion writes: a lead byte takes at most three bytes after it, and
  ## a lone `80` is one U+FFFD that takes nothing after it.

proc writtenHoldsNul(name: string): bool =
  ## Whether `newWideCString` WROTE a NUL code unit before the last unit of
  ## `name`, which must end with `settled`. Read off the conversion's whole
  ## buffer, not decoded here: std/widestrs allocates `name.len + 1` code
  ## units zero-filled (`createWide(result, L * 2 + 2)` over `alloc0`), so
  ## everything past the last unit it wrote is zero, and that last unit is
  ## the final `z`. A NUL unit before it is one the conversion produced.
  ## The library cannot use this reading -- a name need not end in a
  ## settled tail -- which is why it is an independent check of it here.
  doAssert name.endsWith(settled)
  let wide = newWideCString(name)
  var last = name.len
  while last > 0 and int16(wide[last]) == 0'i16:
    dec last
  doAssert int16(wide[last]) == int16(ord('z')),
    "the last unit written is not the final z"
  for index in 0 ..< last:
    if int16(wide[index]) == 0'i16:
      return true
  false

suite "malformed UTF-8 counts as the wide conversion makes it":
  const
    fiveByteLead = "\xF8\x88\x80\x80\x80"    # F8: no UTF-8 lead at all
    sixByteLead = "\xFC\x84\x80\x80\x80\x80" # FC: likewise
    outOfRangeLead = "\xF5\x80\x80\x80"      # F5-F7: beyond U+10FFFF
    truncatedFourByte = "\xF0\x9D"           # a 4-byte lead cut short
    loneSurrogate = "\xED\xA0\x80"           # U+D800 encoded directly
    pastMaxF4 = "\xF4\x90\x80\x80"           # U+110000: past U+10FFFF

  test "each malformed sequence counts the units newWideCString makes":
    # The expected numbers are std/widestrs' decoding, spelled out: an
    # F8/FC lead and each following byte are one U+FFFD apiece; an F5-F7
    # lead, and an F4 lead followed by 90-BF, is decoded as four bytes to a
    # value past U+10FFFF, one U+FFFD; a C1 lead is decoded, overlong, as
    # the ASCII character it encodes.
    check wideUnits(fiveByteLead) == 5
    check wideUnits(sixByteLead) == 6
    check wideUnits(outOfRangeLead) == 1
    check wideUnits(pastMaxF4) == 1
    check wideUnits("\xC1\x80") == 1
    check pipeNameLength(fiveByteLead) == 5
    check pipeNameLength(sixByteLead) == 6
    check pipeNameLength(outOfRangeLead) == 1
    check pipeNameLength(pastMaxF4) == 1
    check pipeNameLength("\xC1\x80") == 1
    for sample in [fiveByteLead, sixByteLead, outOfRangeLead, pastMaxF4,
                   truncatedFourByte, loneSurrogate,
                   "\xC3", "\xC3\x28", "\x80\x80", "a\xE2\x82"]:
      checkpoint "sample " & sample.toHex
      check pipeNameLength(sample) == wideUnits(sample)
      check pipeNameLength(dotPrefix & sample & "z") ==
        wideUnits(dotPrefix & sample & "z")

  test "every short byte sequence counts as newWideCString counts it":
    # All 1- and 2-byte strings over a byte set that covers every lead
    # class std/widestrs distinguishes, continuation bytes, the NUL byte,
    # and the C0/C1 leads that only ever start an overlong encoding.
    #
    # `wideUnits` counts exactly as `pipeNameLength` does, so the length
    # comparison below cannot find a wrong count on its own: the
    # fixed-number cases above anchor the behaviour, and this sweep only
    # guards that `pipeNameLength` keeps counting newWideCString's output
    # rather than a decoding of its own. The NUL half of the sweep is
    # independent: `writtenHoldsNul` reads what the conversion WROTE, and
    # the checks under test must refuse exactly the names where it holds a
    # NUL before the end.
    const interesting = [0x00, 0x41, 0x7F, 0x80, 0xBF, 0xC0, 0xC1, 0xC2,
                         0xDF, 0xE0, 0xED, 0xEF, 0xF0, 0xF4, 0xF5, 0xF7,
                         0xF8, 0xFB, 0xFC, 0xFE, 0xFF]
    var mismatches = 0
    var nulNames = 0
    for a in interesting:
      for b in interesting:
        for sample in [$char(a), $char(a) & $char(b),
                       $char(a) & $char(b) & "\x80\x80\x80"]:
          if pipeNameLength(sample) != wideUnits(sample):
            inc mismatches
            checkpoint "length mismatch on " & sample.toHex
          let name = dotPrefix & sample & settled
          let holdsNul = writtenHoldsNul(name)
          if holdsNul: inc nulNames
          let refused =
            "NUL" in classEndpointProblem(name, endpointNamedPipe)
          if refused != holdsNul or ("NUL" in lengthRefusal(name)) != holdsNul:
            inc mismatches
            checkpoint "NUL mismatch on " & sample.toHex &
              " (the conversion wrote a NUL: " & $holdsNul & ")"
    check mismatches == 0
    # The sweep did reach names with a NUL, overlong ones included.
    check writtenHoldsNul(dotPrefix & "\xC0\x80" & settled)
    check nulNames > 0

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

# Templates, not procs: `check` marks the enclosing test failed only when it
# expands inside the test's body.
template checkNulRefused(name: string) =
  checkpoint "name " & name[0 ..< min(name.len, 24)].toHex
  let problem = classEndpointProblem(name, endpointNamedPipe)
  checkpoint problem
  check "contains a NUL character" in problem
  let refusal = lengthRefusal(name)
  checkpoint refusal
  check "contains a NUL character" in refusal

suite "a pipe name containing a NUL character is refused":
  const
    overlongNuls = ["\xC0\x80", "\xE0\x80\x80", "\xF0\x80\x80\x80"]

  test "a short name with an embedded NUL":
    checkNulRefused(dotPrefix & "abc\0def")
    checkNulRefused(dotPrefix & "abc\0")
    checkNulRefused(questionPrefix & "\0abc")

  test "a long name with a NUL early, which counting to the NUL accepted":
    # The reviewer's probe: 12 units before the NUL, 413 in all.
    let probe = dotPrefix & "abc\0" & repeat('x', 400)
    check pipeNameLength(probe) == 12
    checkNulRefused(probe)

  test "an overlong encoding of NUL is refused like the NUL byte":
    for encoding in overlongNuls:
      check wideUnits(encoding) == 0
      checkNulRefused(dotPrefix & "abc" & encoding & "def")
      checkNulRefused(dotPrefix & "abc" & encoding)
      checkNulRefused(dotPrefix & "abc" & encoding & repeat('x', 400))
    # std/widestrs does not check continuation bytes, so a C0 lead before
    # any byte whose low six bits are zero is U+0000 too.
    checkNulRefused(dotPrefix & "abc\xC0\x40def")

  test "a name with no NUL in its conversion is not refused for one":
    # C1 80 decodes, overlong, to `@`; a C0 lead at the very end is one
    # U+FFFD; F4 90 80 80 is past U+10FFFF and one U+FFFD.
    for name in [dotPrefix & "abc", dotPrefix & "abc\xC1\x80def",
                 dotPrefix & "abc\xC0", dotPrefix & "abc\xF4\x90\x80\x80",
                 dotPrefix & repeated(cyrillic, 200)]:
      checkpoint "name " & name[0 ..< min(name.len, 24)].toHex
      check classEndpointProblem(name, endpointNamedPipe) == ""
      check lengthRefusal(name) == ""

  test "a client naming a class beside such a pipe is refused for its path":
    # The class pipe derived beside `\\.\pipe\abc<NUL>def\runquotad` holds
    # the NUL, so no connect may be tried there: the refusal's cause is the
    # one for a path the platform cannot represent, not a class name the
    # user got wrong, and never one a retry or a daemon could change.
    let endpoint = Endpoint(kind: endpointNamedPipe,
      path: dotPrefix & "abc\0def\\runquotad")
    var cause = ""
    var message = ""
    try:
      discard connectForClass("ci", endpoint)
    except ClassSocketRefusedError as error:
      cause = $error.cause
      message = error.msg
    except CatchableError as error:
      message = $error.name & ": " & error.msg
    checkpoint message
    check cause == "crcPathTooLong"
    check "contains a NUL character" in message
