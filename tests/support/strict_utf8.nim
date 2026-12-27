## A strict UTF-8 check of the tests' own, independent of the daemon's
## `label_text`: what a strict JSON reader (Python's `json`) accepts.

proc strictUtf8*(s: string): bool =
  ## The test's own strict decoder, independent of `label_text`: the
  ## code point by bit arithmetic, then the shortest form, no surrogate,
  ## at most U+10FFFF.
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
