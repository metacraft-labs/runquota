## A lease's label is text that other users' tools read. `runquota leases
## --json` writes each label into a JSON string as it came, and a reader that
## decodes strictly (Python's `json`, and any reader that checks its input is
## UTF-8) refuses the WHOLE listing when one label holds a byte that is not
## UTF-8. So one client could make the listing unreadable for every tool on
## the host. The daemon therefore refuses a request whose label is not valid
## UTF-8, at every request that names a label, and never repairs it.
##
## Valid means RFC 3629: no overlong form, no surrogate (U+D800..U+DFFF), no
## code point above U+10FFFF. `std/unicode.validateUtf8` accepts all three,
## so it is not used here.
##
## TEXT THE DAEMON DID NOT TAKE FROM A REQUEST IS REPAIRED, NOT REFUSED. A
## lease file an older `runquotad` wrote may hold a label cut inside a
## character, or one taken before labels were checked; a daemon that reads
## it must still start and charge that lease. `repairedUtf8` shows each byte
## that does not start a valid sequence as U+FFFD.

proc validSequenceAt(text: string; i: int): int =
  ## The length of the valid UTF-8 sequence (RFC 3629) that starts at byte
  ## `i` of `text`, or 0 when none does.
  let lead = ord(text[i])
  if lead < 0x80:
    return 1
  # How many continuation bytes follow the lead, and the range the first
  # of them must fall in: narrower after E0, ED, F0 and F4, which is what
  # rules out overlong forms, surrogates and code points above U+10FFFF.
  var follow = 0
  var low = 0x80
  var high = 0xBF
  case lead
  of 0xC2 .. 0xDF:
    follow = 1
  of 0xE0:
    follow = 2
    low = 0xA0
  of 0xE1 .. 0xEC, 0xEE .. 0xEF:
    follow = 2
  of 0xED:
    follow = 2
    high = 0x9F
  of 0xF0:
    follow = 3
    low = 0x90
  of 0xF1 .. 0xF3:
    follow = 3
  of 0xF4:
    follow = 3
    high = 0x8F
  else:
    return 0
  if i + follow >= text.len:
    return 0
  let second = ord(text[i + 1])
  if second < low or second > high:
    return 0
  for k in 2 .. follow:
    let next = ord(text[i + k])
    if next < 0x80 or next > 0xBF:
      return 0
  follow + 1

proc firstInvalidUtf8Byte*(text: string): int =
  ## The offset of the first byte of `text` that does not start a valid UTF-8
  ## sequence (RFC 3629), or -1 when the whole of `text` is valid.
  var i = 0
  while i < text.len:
    let length = validSequenceAt(text, i)
    if length == 0:
      return i
    i += length
  -1

proc repairedUtf8*(text: string): string =
  ## `text` with U+FFFD in place of every byte that does not start a valid
  ## UTF-8 sequence (RFC 3629); `text` itself when it is valid.
  if firstInvalidUtf8Byte(text) < 0:
    return text
  var i = 0
  while i < text.len:
    let length = validSequenceAt(text, i)
    if length == 0:
      result.add("\xEF\xBF\xBD")
      inc i
    else:
      result.add(text[i ..< i + length])
      i += length

proc utf8Problem*(what, text: string): string =
  ## Why `text` cannot be `what` (a lease label, a virtual machine name), or
  ## "". It names the rule and the offset, never the text, which is what a
  ## reader could not show.
  let bad = firstInvalidUtf8Byte(text)
  if bad < 0:
    return ""
  what & " must be valid UTF-8; byte " & $bad &
    " does not start a valid sequence"
