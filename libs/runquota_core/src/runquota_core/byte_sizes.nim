## Memory sizes as people type and read them.
##
## ONE PARSER AND ONE RENDERING for every place a size crosses the boundary
## between RunQuota and a person: every size option of every `runquota`
## subcommand (`--mem SIZE`, `--expect-mem SIZE`, `--to SIZE`,
## `--memory-bytes N`), `RUNQUOTA_MEMORY_CAP=<size>`, and the memory-cap
## report. A size that one of them takes, all of them take, as the same
## number of bytes; a size one refuses, all refuse, with `byteSizeRefusal`.
##
## `K`, `M`, `G` and `T` are KiB, MiB, GiB and TiB, because memory is
## allocated in pages and every tool a reader compares against (`free -h`,
## `memory.peak` read by hand, Task Manager) means those. The decimal units
## are the ones whose name says so (`KB`, `MB`, `GB`, `TB`: powers of 1000),
## as in the host file. Letter case never matters: no two units differ only
## by it.
##
## Standard library free (no imports at all), so the static helper libraries
## and the host-file reader can use it alike.

const
  KiB* = 1024'u64
  MiB* = KiB * 1024'u64
  GiB* = MiB * 1024'u64
  TiB* = GiB * 1024'u64

  ByteSizeForms* = "bytes, or a whole number with a K, M, G or T suffix " &
    "(also KiB, MiB, GiB, TiB: 1024-based) or KB, MB, GB, TB (1000-based), " &
    "in any letter case, above 0"
    ## Everything `parseByteSize` takes, for the message that refuses what
    ## it does not.
  ByteSizeUnits = [("kib", KiB), ("mib", MiB), ("gib", GiB), ("tib", TiB),
    ("kb", 1_000'u64), ("mb", 1_000_000'u64), ("gb", 1_000_000_000'u64),
    ("tb", 1_000_000_000_000'u64),
    ("k", KiB), ("m", MiB), ("g", GiB), ("t", TiB)]
    ## Lower case.

proc endsWithUnit(text, unit: string): bool =
  ## Whether `text` ends with `unit` (given in lower case), in any case.
  if text.len < unit.len:
    return false
  for i in 0 ..< unit.len:
    var ch = text[text.len - unit.len + i]
    if ch in {'A' .. 'Z'}:
      ch = chr(ord(ch) + 32)
    if ch != unit[i]:
      return false
  true

proc parseByteSize*(raw: string; value: var uint64): bool =
  ## A positive whole number of bytes, or one with a unit (`ByteSizeForms`):
  ## `K`, `M`, `G`, `T`, alone or with `iB`, are 1024-based; `KB`, `MB`,
  ## `GB`, `TB` are 1000-based; letter case does not matter. Leading and
  ## trailing blanks are ignored. Zero, a fraction, a sign, a blank before
  ## the unit and a value that does not fit in 64 bits are refused: each is
  ## a size spelled wrongly, and a guess at what was meant would be a
  ## different size from the one written. `value` is untouched on refusal.
  var first = 0
  var last = raw.len - 1
  while first <= last and raw[first] in {' ', '\t'}: inc first
  while last >= first and raw[last] in {' ', '\t'}: dec last
  if first > last:
    return false
  var digits = raw[first .. last]
  var multiplier = 1'u64
  for (unit, factor) in ByteSizeUnits:
    if digits.endsWithUnit(unit):
      digits = digits[0 ..< digits.len - unit.len]
      multiplier = factor
      break
  if digits.len == 0 or digits.len > 20:
    return false
  var number = 0'u64
  for ch in digits:
    if ch notin {'0' .. '9'}:
      return false
    let digit = uint64(ord(ch) - ord('0'))
    if number > (high(uint64) - digit) div 10'u64:
      return false
    number = number * 10'u64 + digit
  if number == 0'u64 or number > high(uint64) div multiplier:
    return false
  value = number * multiplier
  true

proc parseByteCount*(raw: string; value: var uint64): bool =
  ## `parseByteSize`, for the readers that took a PLAIN NUMBER OF BYTES
  ## before they took sizes: `runquotad`'s flags, the host file,
  ## `runquota config set` and the Nix hook's lease holder. Hosts carry
  ## files and service definitions written for those, so everything they
  ## took keeps its meaning: 0, digits grouped with `_`
  ## (`103_079_215_104`), leading zeros, a leading `+`, and a blank before
  ## the unit (`96 GiB`). Whether 0 makes sense is the caller's to say.
  ## `value` is untouched on refusal.
  var text = ""
  for ch in raw:
    # A line break is not a blank here: no size spans two lines.
    text.add(if ch == '\t': ' ' else: ch)
  var first = 0
  var last = text.len - 1
  while first <= last and text[first] == ' ': inc first
  while last >= first and text[last] == ' ': dec last
  if first <= last and text[first] == '+': inc first
  if first > last or text[first] notin {'0' .. '9'}:
    return false
  # The digits, without their separators and leading zeros; then the unit.
  var size = ""
  while first <= last and text[first] in {'0' .. '9', '_'}:
    if text[first] != '_' and not (size.len == 0 and text[first] == '0'):
      size.add(text[first])
    inc first
  while first <= last and text[first] == ' ': inc first
  if first <= last and text[first] in {'0' .. '9', '_'}:
    # Two numbers (`1 0`), not a number and its unit.
    return false
  let zero = size.len == 0
  if zero:
    # Zero of any unit is zero, but the unit must still be one.
    size.add('1')
  for i in first .. last:
    size.add(text[i])
  var parsed = 0'u64
  if not parseByteSize(size, parsed):
    return false
  value = if zero: 0'u64 else: parsed
  true

proc byteSizeRefusal*(option, given: string): string =
  ## The one message for a size `parseByteSize` refuses: the option, every
  ## form it takes, and what it was given.
  option & " takes a size: " & ByteSizeForms & "; got `" & given & "`"

proc formatBinaryBytes*(bytes: uint64): string =
  ## `2.0 GiB`, `512.0 MiB`, `1.5 KiB`: the largest binary unit the value
  ## reaches, with one decimal (rounded half up); below 1 KiB, `N bytes`.
  ## One decimal because the report this serves compares a cap with a peak
  ## and with the peak before it, and those differ in the first decimal far
  ## more often than in the integer part.
  if bytes < KiB:
    return $bytes & " bytes"
  var unit = KiB
  var name = "KiB"
  for (factor, label) in [(MiB, "MiB"), (GiB, "GiB"), (TiB, "TiB")]:
    if bytes >= factor:
      unit = factor
      name = label
  # Tenths of the unit, rounded half up, without floating point: exact for
  # every 64-bit value. Nothing here overflows: the remainder is below the
  # largest unit (2^40), so ten times it is below 2^44, and the whole part
  # of a 64-bit value in TiB is below 2^24.
  let whole = bytes div unit
  let rest = bytes mod unit
  let tenths = whole * 10'u64 + (rest * 10'u64 + unit div 2'u64) div unit
  $(tenths div 10'u64) & "." & $(tenths mod 10'u64) & " " & name
