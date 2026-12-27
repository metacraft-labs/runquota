## The strict UTF-8 check that guards lease labels (`label_text`).
##
## Decisions pinned: valid is RFC 3629, so an overlong form, a surrogate
## (U+D800..U+DFFF), a code point above U+10FFFF, a lead byte C0, C1 or F5..FF,
## a lone continuation byte and a sequence cut short are all refused, and
## every other sequence is accepted; the offset is that of the first byte
## that does not start a valid sequence; the problem text names the rule and
## the offset, never the text. `std/unicode.validateUtf8` accepts the first
## three, which is why the module has its own check.
##
## Each case names the change that fails it. The exhaustive cases compare
## against an independent oracle that decodes the code point by bit
## arithmetic and then checks its range, rather than reusing the lead-byte
## table. NO MOCKS: pure functions over strings.

import std/[strutils, unittest]

import runquota_daemon/label_text

proc oracleValid(s: string): bool =
  ## Valid UTF-8 by decoding: the shortest form, no surrogate, at most
  ## U+10FFFF.
  var i = 0
  while i < s.len:
    let b = ord(s[i])
    if b < 0x80:
      inc i
      continue
    var n = 0
    var cp = 0
    var least = 0
    if (b and 0xE0) == 0xC0:
      n = 1
      cp = b and 0x1F
      least = 0x80
    elif (b and 0xF0) == 0xE0:
      n = 2
      cp = b and 0x0F
      least = 0x800
    elif (b and 0xF8) == 0xF0:
      n = 3
      cp = b and 0x07
      least = 0x10000
    else:
      return false
    if i + n >= s.len:
      return false
    for k in 1 .. n:
      let c = ord(s[i + k])
      if (c and 0xC0) != 0x80:
        return false
      cp = (cp shl 6) or (c and 0x3F)
    if cp < least or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF):
      return false
    i += n + 1
  true

proc bytesOf(values: openArray[int]): string =
  for v in values:
    result.add(chr(v))

suite "strict UTF-8 for lease labels":
  test "ASCII, two, three and four byte text is valid (mutation: refuse every non-ASCII byte)":
    for text in ["", "job-1", "repro develop --list", "\xC3\xA9tude",
                 "\xE2\x82\xAC 5", "\xF0\x9D\x84\x9E", "\xEF\xBF\xBD",
                 "\xF4\x8F\xBF\xBF", "\xED\x9F\xBF", "\xEE\x80\x80"]:
      check firstInvalidUtf8Byte(text) == -1
      check utf8Problem("a lease label", text) == ""

  test "an overlong form is refused (mutation: std validateUtf8)":
    check firstInvalidUtf8Byte("\xC0\xAF") == 0
    check firstInvalidUtf8Byte("\xC1\xBF") == 0
    check firstInvalidUtf8Byte("ab\xE0\x80\xAF") == 2
    check firstInvalidUtf8Byte("\xE0\x9F\xBF") == 0
    check firstInvalidUtf8Byte("\xF0\x8F\xBF\xBF") == 0

  test "a surrogate is refused (mutation: std validateUtf8)":
    check firstInvalidUtf8Byte("x\xED\xA0\x80") == 1
    check firstInvalidUtf8Byte("\xED\xBF\xBF") == 0

  test "a code point above U+10FFFF and leads F5..FF are refused (mutation: std validateUtf8)":
    check firstInvalidUtf8Byte("\xF4\x90\x80\x80") == 0
    for lead in 0xF5 .. 0xFF:
      check firstInvalidUtf8Byte(bytesOf([lead, 0x80, 0x80, 0x80])) == 0

  test "stray, cut and broken sequences are refused at their first byte (mutation: return the offset of the bad continuation)":
    check firstInvalidUtf8Byte("bad\xFF\xFElabel") == 3
    check firstInvalidUtf8Byte("\x80") == 0
    check firstInvalidUtf8Byte("ok\xE2\x82") == 2
    check firstInvalidUtf8Byte("\xE2\x28\xA1") == 0
    check firstInvalidUtf8Byte("\xF0\x9D\x84") == 0
    check firstInvalidUtf8Byte("\xC3\xA9\xC3") == 2

  test "the problem names the rule and the offset, never the text (mutation: append the label)":
    let problem = utf8Problem("a lease label", "secret\xFF")
    check problem == "a lease label must be valid UTF-8; byte 6 does not " &
      "start a valid sequence"
    check "secret" notin problem
    check utf8Problem("a virtual machine name", "\xFF").startsWith(
      "a virtual machine name must be valid UTF-8")

  test "every sequence of one to three bytes agrees with the oracle (mutation: widen any lead's range)":
    var mismatches = 0
    var checked = 0
    var s1 = newString(1)
    for a in 0 .. 255:
      s1[0] = chr(a)
      inc checked
      if (firstInvalidUtf8Byte(s1) < 0) != oracleValid(s1): inc mismatches
    var s2 = newString(2)
    for a in 0 .. 255:
      for b in 0 .. 255:
        s2[0] = chr(a)
        s2[1] = chr(b)
        inc checked
        if (firstInvalidUtf8Byte(s2) < 0) != oracleValid(s2): inc mismatches
    var s3 = newString(3)
    for a in 0 .. 255:
      for b in 0 .. 255:
        for c in 0 .. 255:
          s3[0] = chr(a)
          s3[1] = chr(b)
          s3[2] = chr(c)
          inc checked
          if (firstInvalidUtf8Byte(s3) < 0) != oracleValid(s3): inc mismatches
    check checked == 256 + 65536 + 16777216
    check mismatches == 0

  test "every four-byte lead and second byte agrees with the oracle (mutation: let F4 take 90..BF)":
    const edges = [0x00, 0x41, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF,
                   0xC0, 0xFF]
    var mismatches = 0
    var accepted = 0
    var s = newString(4)
    for a in 0xF0 .. 0xFF:
      for b in 0 .. 255:
        for c in edges:
          for d in edges:
            s[0] = chr(a)
            s[1] = chr(b)
            s[2] = chr(c)
            s[3] = chr(d)
            let valid = firstInvalidUtf8Byte(s) < 0
            if valid: inc accepted
            if valid != oracleValid(s): inc mismatches
    # Anti-vacuity: the loop does reach valid four-byte sequences.
    check accepted > 0
    check mismatches == 0

suite "repairing text the daemon reads back":
  const Replacement = "\xEF\xBF\xBD"

  test "valid text is returned unchanged (mutation: replace every non-ASCII byte)":
    for good in ["", "plain", "\xC3\xA9tude \xE2\x82\xAC \xF0\x9D\x84\x9E"]:
      check repairedUtf8(good) == good

  test "each byte that starts no valid sequence becomes one U+FFFD (mutation: drop it)":
    check repairedUtf8("a\xFFb") == "a" & Replacement & "b"
    # A character cut by an older lease file: two bytes, two replacements.
    check repairedUtf8("old-\xE2\x82") == "old-" & Replacement & Replacement
    # A surrogate and an overlong form are three bytes that start nothing.
    check repairedUtf8("\xED\xA0\x80") == Replacement.repeat(3)
    check repairedUtf8("\xE0\x80\xAF!") == Replacement.repeat(3) & "!"
    # The valid character after a bad byte is kept whole.
    check repairedUtf8("\x80\xC3\xA9") == Replacement & "\xC3\xA9"

  test "every repaired one- to three-byte sequence is valid and keeps the valid ones (mutation: skip the continuation check)":
    var checked = 0
    var bad = 0
    var s = newString(3)
    for a in 0 .. 255:
      for b in 0 .. 255:
        for c in [0x00, 0x7F, 0x80, 0x9F, 0xA0, 0xBF, 0xC0, 0xFF]:
          s[0] = chr(a)
          s[1] = chr(b)
          s[2] = chr(c)
          let fixed = repairedUtf8(s)
          inc checked
          if not oracleValid(fixed): inc bad
          if oracleValid(s) and fixed != s: inc bad
    check checked == 256 * 256 * 8
    check bad == 0
