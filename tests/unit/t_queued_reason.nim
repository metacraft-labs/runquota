## Why a queued request waits: reading the reason from an `explain` answer
## (`runquota_client/queued_reason`) and the lines `runquota jobserver` says
## about it (`waitingLine`).
##
## NO MOCKS. The answers are the daemon's own `explain` form, written out;
## the end-to-end case against a real daemon is
## `tests/integration/t_jobserver_command.nim`,
## `queued_lease_says_why_off_a_terminal`.
import std/[monotimes, options, strutils, times, unittest]
import runquota_client
import runquota_core
import runquota_cli_support/jobserver_command

const answer = """{"leases":[
  {"id":7,"session_id":3,"state":"queued","diagnostic":{"code":"diagDenied",
   "message":"waiting for resource budget",
   "detail":"candidate does not fit current CPU, memory, IO, or pool budget"}},
  {"id":8,"session_id":3,"state":"queued","diagnostic":{"code":"diagSomethingNew",
   "message":"waiting for benchmark isolation","detail":""}},
  {"id":9,"session_id":3,"state":"granted","diagnostic":{"code":"diagOk",
   "message":"","detail":""}}]}"""

proc reason(message: string; detail = ""): Diagnostic =
  Diagnostic(code: diagDenied, message: message, detail: detail)

proc waitedFor(notice: QueueNotice; millis: int64): QueueNotice =
  ## The same notice, its wait begun `millis` ago.
  notice.startedAt = getMonoTime() - initDuration(milliseconds = millis)
  notice

suite "the reason in an explain answer":
  test "a queued lease's diagnostic is read, code and detail included":
    let got = queuedReasonFrom(answer, 7)
    check got.isSome
    check got.get().code == diagDenied
    check got.get().message == "waiting for resource budget"
    check "does not fit" in got.get().detail

  test "a code this client does not know is read as denied":
    check queuedReasonFrom(answer, 8).get().code == diagDenied
    check queuedReasonFrom(answer, 8).get().message ==
      "waiting for benchmark isolation"

  test "no reason: a lease not shown, an empty message, an error answer, " &
      "or text that is not JSON":
    check queuedReasonFrom(answer, 42).isNone
    check queuedReasonFrom(answer, 9).isNone
    check queuedReasonFrom("""{"error":"unknown inspection subject"}""",
      7).isNone
    check queuedReasonFrom("not json", 7).isNone
    check queuedReasonFrom("[]", 7).isNone

  test "an answer larger than the bound is not parsed":
    var big = answer[0 ..< answer.len - 2]
    big.add(",{\"id\":10,\"label\":\"" &
      repeat('x', MaxReasonAnswerBytes) & "\"}]}")
    check big.len > MaxReasonAnswerBytes
    check queuedReasonFrom(big, 7).isNone
    check queuedReasonFrom(answer, 7).isSome

  test "of an answer in parts no more is kept than the bound and one part":
    let part = repeat('x', 40_000)
    var kept = ""
    for _ in 1 .. 100:
      kept.keepPart(part, MaxReasonAnswerBytes)
    check kept.len > MaxReasonAnswerBytes
    check kept.len <= MaxReasonAnswerBytes + part.len
    check queuedReasonFrom(kept, 7).isNone
    # An answer within the bound is joined whole.
    var whole = ""
    for at in countup(0, answer.high, 100):
      whole.keepPart(answer[at .. min(at + 99, answer.high)],
        MaxReasonAnswerBytes)
    check whole == answer
    check queuedReasonFrom(whole, 7).isSome

  test "control characters from the daemon never reach the terminal":
    check printable("a\e[31mred\e[0m\tb\x7Fc") == "a?[31mred?[0m?b?c"
    # The UTF-8 form of the one-character CSI (U+009B), and of NEL (U+0085).
    check printable("x\xC2\x9B2Jy\xC2\x85z") == "x?2Jy?z"
    # Ordinary UTF-8 is kept: U+00A0 and an accented letter.
    check printable("\xC2\xA0caf\xC3\xA9") == "\xC2\xA0caf\xC3\xA9"
    check reasonText(reason("waiting\e]0;owned\a", "line1\nline2")) ==
      "waiting?]0;owned? (line1?line2)"

  test "the text for a person: message, then detail in parentheses":
    check reasonText(reason("waiting on host memory", " 2 GiB short ")) ==
      "waiting on host memory (2 GiB short)"
    check reasonText(reason("waiting for resource budget")) ==
      "waiting for resource budget"

suite "what the bridge says while it waits":
  test "off a terminal: silent for five seconds, then one line with the " &
      "reason":
    let notice = newQueueNotice(false).waitedFor(4_000)
    check notice.waitingLine("a lease (width 1)",
      reason("waiting for resource budget")) == ""
    discard notice.waitedFor(QueueNoticeOffTerminalMillis + 10)
    check notice.waitingLine("a lease (width 1)",
      reason("waiting for resource budget")) ==
      "runquota jobserver: waiting for a lease (width 1): " &
      "waiting for resource budget"

  test "on a terminal the line comes after one second":
    let notice = newQueueNotice(true).waitedFor(QueueNoticeMillis + 10)
    check notice.waitingLine("a lease", reason("waiting on CPU pressure")) ==
      "runquota jobserver: waiting for a lease: waiting on CPU pressure"

  test "again only when the message changes, not its detail":
    let notice = newQueueNotice(false).waitedFor(
      QueueNoticeOffTerminalMillis + 10)
    check notice.waitingLine("a lease",
      reason("waiting on host memory", "1 GiB short")).len > 0
    check notice.waitingLine("a lease",
      reason("waiting on host memory", "3 GiB short")) == ""
    check notice.waitingLine("a lease", reason("")) == ""
    check notice.waitingLine("a lease",
      reason("waiting for benchmark isolation")) ==
      "runquota jobserver: still waiting for a lease: " &
      "waiting for benchmark isolation"
    check notice.waitingLine("a lease",
      reason("waiting for benchmark isolation")) == ""

  test "figures that move inside the message are no new reason":
    for (first, later) in [
        ("waiting on host load (12.34 > 10.00)",
          "waiting on host load (9.87 > 10.00)"),
        # The daemon names a size in the largest unit that divides it.
        ("waiting for memory room: 1 GiB free for its memory cap, needs " &
          "2 GiB",
          "waiting for memory room: 1073737728 bytes free for its memory " &
          "cap, needs 2 GiB")]:
      let notice = newQueueNotice(false).waitedFor(
        QueueNoticeOffTerminalMillis + 10)
      # The figures themselves are shown.
      check notice.waitingLine("a lease", reason(first)).endsWith(first)
      check notice.waitingLine("a lease", reason(later)) == ""
      check notice.waitingLine("a lease",
        reason("waiting for resource budget")).len > 0

  test "words that change after a figure are a new reason":
    let notice = newQueueNotice(false).waitedFor(
      QueueNoticeOffTerminalMillis + 10)
    check notice.waitingLine("a lease",
      reason("held (2 waiting) for memory")).len > 0
    check notice.waitingLine("a lease",
      reason("held (13 waiting) for memory")) == ""
    check notice.waitingLine("a lease",
      reason("held (13 waiting) for CPU")).endsWith("for CPU")
    # A unit is part of the figure only where it is a whole word.
    check reasonWords("needs 2 GiBs, 3 Bytes, 1.5 GiB.") ==
      "needs # GiBs, # Bytes, #."

  test "a daemon that gives no reason: the waiting line without one":
    let notice = newQueueNotice(false).waitedFor(
      QueueNoticeOffTerminalMillis + 10)
    check notice.waitingLine("a lease", reason("")) ==
      "runquota jobserver: waiting for a lease"
