## A line that any user can cause is written so many times a minute, and the
## ones left out are counted, never silently lost.
##
## Mutations: no limit; the count of left-out lines dropped; one budget for both
## kinds of refusal.

import std/unittest

import runquota_daemon/log_budget

suite "the budget of a log line":
  test "ten a minute, then a count":
    var budget = LogBudget()
    var held = 0'i64
    for i in 1 .. LinesPerWindow:
      check budget.admitLine(1_000 + int64(i), held)
      check held == 0
    for i in 1 .. 25:
      check not budget.admitLine(2_000, held)
    check budget.admitLine(1_001 + WindowMillis, held)
    check held == 25
    check budget.admitLine(1_002 + WindowMillis, held)
    check held == 0

  test "a quiet hour says nothing of the past":
    var budget = LogBudget()
    var held = 7'i64
    check budget.admitLine(5, held)
    check held == 0
    check budget.admitLine(60 * WindowMillis, held)
    check held == 0

  test "refusals of one kind leave the other kind its lines":
    # `true`: the asker may release a lease, and this one could not be.
    var log = RefusalLog()
    var held = 0'i64
    for i in 1 .. LinesPerWindow + 5:
      check log.admitRefusal(false, 1_000, held) ==
        (i <= LinesPerWindow)
    check log.admitRefusal(true, 1_001, held)
    check held == 0
    check log.admitRefusal(false, 1_000 + WindowMillis, held)
    check held == 5
