## Why a queued request waits, read from the daemon's `explain` inspection
## of the client's own session (`InspectionRequest`, subject "explain").
##
## The daemon keeps each queued lease's diagnostic current at the end of
## every admission pass and shows it there as
## `{"leases":[{"id":N, ..., "diagnostic":{"code":..,"message":..,"detail":..}}]}`
## (`leasesJson` in `runquota_daemon`). A `GrantNext` answer carries only
## grants and denials, so this is how a waiting client learns that the reason
## changed without a protocol message of its own.
##
## std/json is used here, inside the module only, as `pressure_text` does:
## nothing it returns holds a `JsonNode`.
import std/[json, options, strutils]
import runquota_core

const MaxReasonAnswerBytes* = 64 * 1024
  ## The largest `explain` answer this module parses. The answer may come
  ## in parts, so the transport's limit on one frame does not bound it. One
  ## lease takes one to two thousand bytes in it, so this is room for some
  ## dozens of leases in one session. A longer answer is not kept or parsed
  ## at every refresh, and the reason stays as it was.

proc keepPart*(answer: var string; part: string; keepBytes: int) =
  ## Joins one part of an answer, until the answer is longer than
  ## `keepBytes`; later parts are dropped. The caller still reads them, for
  ## they stand on the connection before the next answer. What is kept is
  ## then itself longer than `keepBytes`, so a reader with that bound sees
  ## that the answer was too long and never takes its beginning for all.
  if answer.len <= keepBytes:
    answer.add(part)

proc queuedReasonFrom*(explainJson: string; leaseId: uint64): Option[Diagnostic] =
  ## The diagnostic the daemon shows for lease `leaseId` in an `explain`
  ## answer, or none: an answer that does not parse, an error answer (an
  ## older daemon that does not know the subject), a lease that is not in
  ## it, or one shown without a diagnostic message. The code is kept when
  ## this client knows its name, and is `diagDenied` otherwise: what a
  ## waiting request is told is the message and its detail.
  if explainJson.len > MaxReasonAnswerBytes:
    return none(Diagnostic)
  var root: JsonNode
  try:
    root = parseJson(explainJson)
  except CatchableError:
    return none(Diagnostic)
  if root.kind != JObject:
    return none(Diagnostic)
  let leases = root{"leases"}
  if leases.isNil or leases.kind != JArray:
    return none(Diagnostic)
  for lease in leases:
    if lease.kind != JObject:
      continue
    let id = lease{"id"}
    if id.isNil or id.kind != JInt or uint64(id.getBiggestInt()) != leaseId:
      continue
    let diag = lease{"diagnostic"}
    if diag.isNil or diag.kind != JObject:
      return none(Diagnostic)
    let message = diag{"message"}.getStr()
    if message.len == 0:
      return none(Diagnostic)
    var code = diagDenied
    let codeName = diag{"code"}.getStr()
    for known in DiagnosticCode:
      if $known == codeName:
        code = known
    return some(Diagnostic(code: code, message: message,
      detail: diag{"detail"}.getStr()))
  none(Diagnostic)

proc printable*(text: string): string =
  ## `text` safe to print on a terminal: each C0 control byte (below 0x20),
  ## DEL (0x7f) and each UTF-8-encoded C1 control (U+0080..U+009F, among
  ## them the single-character CSI) becomes `?`. The text comes from the
  ## daemon, which repeats what clients sent it; an escape sequence in it
  ## must not reach the user's terminal as one.
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let c = text[i]
    if c == '\xC2' and i + 1 < text.len and text[i + 1] in {'\x80' .. '\x9F'}:
      result.add('?')
      i += 2
      continue
    if c < ' ' or c == '\x7F':
      result.add('?')
    else:
      result.add(c)
    inc i

proc reasonWords*(message: string): string =
  ## What tells one reason from another: the message without its figures.
  ## Some messages carry figures that move while the reason stays the same,
  ## as in "waiting on host load (12.34 > 10.00)". A figure is a run of
  ## digits, with a decimal point inside it, and the unit of a size after
  ## it, for "1 GiB" may be "1073741823 bytes" a moment later. `#` stands
  ## for it.
  const sizeUnits = [" bytes", " B", " KiB", " MiB", " GiB", " TiB"]
  var i = 0
  while i < message.len:
    if message[i] notin Digits:
      result.add(message[i])
      inc i
      continue
    while i < message.len and (message[i] in Digits or
        (message[i] == '.' and i + 1 < message.len and
          message[i + 1] in Digits)):
      inc i
    for unit in sizeUnits:
      let after = i + unit.len
      if message.continuesWith(unit, i) and
          (after == message.len or message[after] notin Letters):
        i = after
        break
    result.add('#')

proc reasonText*(reason: Diagnostic): string =
  ## One line for a person: the message, and the detail in parentheses
  ## when there is one, with control characters replaced (`printable`).
  let message = printable(reason.message)
  let detail = printable(reason.detail.strip())
  if detail.len == 0: message
  else: message & " (" & detail & ")"
