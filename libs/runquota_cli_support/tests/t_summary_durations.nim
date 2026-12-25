## Which runs `stats summary` takes its durations from: those whose command
## ended by itself and took its tree with it.
##
## ONE CASE PER KIND OF END. Each folds the same two ordinary runs (100 ms and
## 300 ms) with one run of that kind whose duration (9000 ms) could not be
## missed in `max`, and says whether it may be there.
##
## THE ROWS ARE WRITTEN HERE, not by a daemon, in the shape `stats export`
## gives them. That shape and the store behind it are covered by
## `tests/integration/t_stats_cli_verbs.nim`, which holds rows of both kinds of
## `degraded` as well; that a real leftover makes a row `degraded` is covered by
## `runquota_process/tests/t_tree_cpu_without_memory_counters.nim`.
##
## Falsifying mutations, each red in the case named:
## * the end not looked at: every "cut short" case;
## * the tree not looked at: "leftovers";
## * the lease not looked at: "without a daemon";
## * the run's grade read in place of the execution's: "a run that dropped
##   observations";
## * `degraded` alone deciding: "without a daemon" and "signalled, by a launcher
##   that does not say `degraded`".
import std/[json, tables, unittest]

import runquota_cli_support/stats
import runquota_protocol

const Long = 9_000

proc row(millis: int; termination = "exited"; status = 0;
         completeness = "complete"; leased = true;
         runDropped = 0): JsonNode =
  %*{"host_id": "h", "hardware_id": "p", "cpu_model": "cpu",
     "logical_cores": 8, "started_at_unix_millis": 1_000,
     "duration_millis": millis, "termination": termination,
     "exit_status": status, "peak_rss_bytes": 1,
     "capture_completeness": completeness,
     "run_capture_completeness":
    (if runDropped > 0: "degraded" else: "complete"),
     "run_dropped_observations": runDropped,
     "lease_id": (if leased: %7 else: newJNull())}

proc summaryOf(rows: openArray[JsonNode]): StatsAnswerView =
  var response = StatsResponseMessage(captureEnabled: true)
  for entry in rows:
    response.extensionRows.add(ExtensionRowWire(values: @[$entry]))
  viewOfSummary(StatsOptions(verb: svSummary, statsKey: "k", limit: 600),
    response, 1)

template checkCounts(kind: JsonNode; counts: bool) =
  ## `check` reports the line of the case that uses this.
  let view = summaryOf([row(100), kind, row(300)])
  check view.summaries.len == 1
  let summary = view.summaries[0]
  check summary.runs == 3
  check summary.durationsPresent
  check summary.timedRuns == (if counts: 3 else: 2)
  check summary.maxMillis == (if counts: Long else: 300)

suite "the durations of stats summary":
  test "a run that succeeded counts":
    checkCounts(row(Long), counts = true)

  test "a run that exited non-zero counts":
    checkCounts(row(Long, status = 143), counts = true)

  test "cut short: signalled":
    checkCounts(row(Long, "signalled", 143, "degraded"), counts = false)

  test "cut short: signalled, by a launcher that does not say `degraded`":
    checkCounts(row(Long, "signalled", 143, "complete"), counts = false)

  test "cut short: timed out":
    checkCounts(row(Long, "timeout", 137), counts = false)

  test "cut short: killed for memory by the kernel":
    checkCounts(row(Long, "oom_killed", 137), counts = false)

  test "cut short: killed at its memory cap":
    checkCounts(row(Long, "cap_exceeded", 137), counts = false)

  test "cut short: cancelled":
    checkCounts(row(Long, "refused"), counts = false)

  test "an end this reader does not know does not count":
    # What a later daemon writes for a lease it reclaimed, for one.
    checkCounts(row(Long, "some_later_word"), counts = false)

  test "leftovers: the command exited and its tree ran on":
    checkCounts(row(Long, completeness = "degraded"), counts = false)
    checkCounts(row(Long, status = 124, completeness = "degraded"),
      counts = false)

  test "without a daemon: `degraded`, but the duration is the run's":
    checkCounts(row(Long, completeness = "degraded", leased = false),
      counts = true)

  test "a run that dropped observations: its executions still count":
    checkCounts(row(Long, runDropped = 3), counts = true)

  test "without a daemon and signalled does not count":
    checkCounts(row(Long, "signalled", 143, "degraded", leased = false),
      counts = false)

  test "no run counts: no durations, and the answer says why":
    let view = summaryOf([row(Long, "timeout", 137),
      row(Long, completeness = "degraded")])
    check view.summaries[0].runs == 2
    check view.summaries[0].timedRuns == 0
    check not view.summaries[0].durationsPresent
    check view.caveats.len == 1
    # The runs are still counted under how they ended.
    check view.summaries[0].ended["timeout"] == 1
    check view.summaries[0].ended["ok"] == 1
