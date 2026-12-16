## `runquota bench compare`'s judgement (`compareBench`), given the hub's
## baseline document (docs/database.md, "Benchmark records").
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * A metric regresses past the threshold in its recorded direction: a
##   `smaller` metric above it, a `bigger` one below it; within it, it does
##   not. Exit 1 and 0. Mutation: the direction ignored (a faster `bigger`
##   metric flagged).
## * Fewer than three baseline results, or no baseline at all, is exit 3,
##   and each such metric is reported UNMET, never as a pass. Mutation: the
##   floor dropped.
## * `--threshold-from-extra` reads `alert-threshold=NNN%`, clamped to
##   [105 %, 120 %].
## * The markdown begins with the marker the workflow finds its comment by.
##
## NO MOCKS: the comparison is a pure function of its inputs.

import std/[json, strutils, unittest]

import runquota_cli_support/bench
import runquota_protocol

proc entry(metric: string; value: float64; extra = ""): BenchmarkResultWire =
  BenchmarkResultWire(metric: metric, unit: "ms", value: value, samples: 5,
    shape: "unimodal", extra: extra)

proc baseline(metrics: openArray[(string, string, float64, int)]): JsonNode =
  var all = newJArray()
  for (metric, direction, median, count) in metrics:
    all.add(%*{"metric": metric, "direction": direction, "median": median,
      "count": count, "commits": []})
  %*{"suite": "s", "class": "c", "runs": 10, "metrics": all}

suite "bench compare":
  test "past the threshold in the metric's own direction":
    let doc = baseline([("wall", "smaller", 100.0, 5),
      ("ops", "bigger", 100.0, 5)])
    let fine = compareBench("s", "Linux", @[entry("wall", 115.0),
      entry("ops", 90.0)], doc, 120.0, false)
    check fine.exitCode == 0
    let slow = compareBench("s", "Linux", @[entry("wall", 130.0)], doc,
      120.0, false)
    check slow.exitCode == 1
    check slow.regressions == @["wall"]
    # `bigger` is better: faster is no regression, far slower is.
    check compareBench("s", "Linux", @[entry("ops", 300.0)], doc, 120.0,
      false).exitCode == 0
    check compareBench("s", "Linux", @[entry("ops", 80.0)], doc, 120.0,
      false).regressions == @["ops"]

  test "no baseline is exit 3, and UNMET":
    let thin = baseline([("wall", "smaller", 100.0, 2)])
    let outcome = compareBench("s", "Linux", @[entry("wall", 500.0)], thin,
      120.0, false)
    check outcome.exitCode == 3
    check "UNMET" in outcome.markdown
    check compareBench("s", "Linux", @[entry("wall", 1.0)], newJNull(),
      120.0, false).exitCode == 3

  test "the per-metric threshold from extra, clamped":
    check thresholdFromExtra("alert-threshold=110%", 120.0) == 110.0
    check thresholdFromExtra("x alert-threshold=150% y", 120.0) == 120.0
    check thresholdFromExtra("alert-threshold=101%", 120.0) == 105.0
    check thresholdFromExtra("nothing", 115.0) == 115.0
    let doc = baseline([("wall", "smaller", 100.0, 5)])
    check compareBench("s", "Linux", @[entry("wall", 112.0,
      "alert-threshold=110%")], doc, 120.0, true).exitCode == 1
    check compareBench("s", "Linux", @[entry("wall", 112.0,
      "alert-threshold=110%")], doc, 120.0, false).exitCode == 0

  test "the comment's marker":
    let outcome = compareBench("throughput", "macOS", @[entry("wall", 1.0)],
      baseline([]), 120.0, false)
    check outcome.markdown.startsWith(
      "<!-- runquota-bench:throughput:macOS -->\n")
