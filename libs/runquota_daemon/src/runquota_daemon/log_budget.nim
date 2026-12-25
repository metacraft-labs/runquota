## HOW OFTEN A LINE THAT ANY USER CAN CAUSE GOES INTO THE DAEMON'S LOG.
##
## A refusal is worth a line, a loop of them is not: the log is a file or a
## journal that everything on the host shares. So many lines are written in
## each window of a minute, the rest are counted, and the next one written says
## how many were left out.

const
  LinesPerWindow* = 10
  WindowMillis* = 60_000'i64

type LogBudget* = object
  windowStart: int64
  written: int
  held: int64
    ## Lines left out since the last one written.

type RefusalLog* = object
  ## The refusals of a request that only some users may make. The two kinds
  ## have a budget each, so what one of them asks never hides the other.
  permitted: LogBudget
    ## The asker may make the request; this one could not be done.
  notPermitted: LogBudget

proc admitLine*(budget: var LogBudget; nowMillis: int64;
                heldBefore: var int64): bool =
  ## Whether to write a line now. When true, `heldBefore` is how many were
  ## left out before it.
  if budget.written == 0 or nowMillis - budget.windowStart >= WindowMillis:
    budget.windowStart = nowMillis
    budget.written = 0
  if budget.written >= LinesPerWindow:
    inc budget.held
    return false
  inc budget.written
  heldBefore = budget.held
  budget.held = 0
  true

proc admitRefusal*(log: var RefusalLog; permitted: bool; nowMillis: int64;
                   heldBefore: var int64): bool =
  ## `admitLine` on the budget of the refusal's own kind.
  if permitted: log.permitted.admitLine(nowMillis, heldBefore)
  else: log.notPermitted.admitLine(nowMillis, heldBefore)
