## Strict UTF-8 (RFC 3629) for text that other tools read: no
## overlong form, no surrogate (U+D800..U+DFFF), no code point above
## U+10FFFF. `std/unicode.validateUtf8` accepts all three, so it is not used.
## The daemon refuses a lease label, virtual machine name, session name or
## session group name that is not valid; text it must keep (a command stats
## id, which never fails a request, and a label or stats key read back from
## disk) is repaired with `repairedUtf8` instead, and a length cap is applied
## with `utf8Cut`, never inside a character. A virtual machine's lease-file
## entry whose name is not valid is not used (`vm_records`).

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

func utf8Cut*(text: string; limit: int): int =
  ## Where `text` is cut to at most `limit` bytes: at `limit`, or before the
  ## character that `limit` would split. At most three continuation bytes
  ## are stepped back over, the tail of the longest character.
  result = max(0, min(limit, text.len))
  var back = 0
  while result > 0 and result < text.len and back < 3 and
      (ord(text[result]) and 0xC0) == 0x80:
    dec result
    inc back

proc utf8Problem*(what, text: string): string =
  ## Why `text` cannot be `what` (a lease label, a session name), or
  ## "". It names the rule and the offset, never the text, which is what a
  ## reader could not show.
  let bad = firstInvalidUtf8Byte(text)
  if bad < 0:
    return ""
  what & " must be valid UTF-8; byte " & $bad &
    " does not start a valid sequence"
