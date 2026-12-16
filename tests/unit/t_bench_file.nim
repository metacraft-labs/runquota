## The benchmark interchange file as `runquota bench record` reads it
## (`runquota_cli_support/bench`, docs/database.md "Benchmark records").
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Every field of an entry is read; a per-entry `direction` wins over
##   `--direction`, which fills in the entries without one.
## * The whole file is refused, naming each problem: no direction for an
##   entry and no `--direction` (naming the entries), a metric named twice,
##   a missing unit, value, samples or shape, a direction that is neither
##   `smaller` nor `bigger`, a field past its bound, not an array, empty.
##   Mutations: the duplicate check dropped; the samples check dropped.
##
## NO MOCKS: the parser under test and std/json.

import std/[json, options, strutils, unittest]

import runquota_cli_support/bench
import runquota_protocol

proc problemsOf(node: JsonNode; direction = none(bool)): string =
  parseBenchFile($node, direction).problems.join(" | ")

suite "the interchange file":
  test "entries are read, and --direction fills in the missing ones":
    let parsed = parseBenchFile($(%*[
      {"name": "wall", "unit": "ms", "value": 12.5, "samples": 10,
       "shape": "unimodal", "verdict": "MET", "condition_gap": "none",
       "extra": "alert-threshold=110%"},
      {"name": "ops", "unit": "1/s", "value": 900, "samples": 3,
       "shape": "bimodal", "direction": "bigger"}]), some(false))
    check parsed.problems.len == 0
    check parsed.results.len == 2
    check parsed.results[0] == BenchmarkResultWire(metric: "wall",
      unit: "ms", value: 12.5, bigger: false, samples: 10,
      shape: "unimodal", verdict: "MET", conditionGap: "none",
      extra: "alert-threshold=110%")
    check parsed.results[1].bigger
    check parsed.results[1].value == 900.0

  test "refused whole, naming each problem":
    let base = %*{"name": "wall", "unit": "ms", "value": 1, "samples": 1,
      "shape": "unimodal"}
    check "no direction for wall, ops" in problemsOf(%*[base,
      {"name": "ops", "unit": "1/s", "value": 2, "samples": 1,
       "shape": "unimodal"}])
    check "named before" in problemsOf(%*[base, base], some(true))
    for (field, says) in [("unit", "no unit"), ("value", "no numeric value"),
                          ("samples", "no samples"), ("shape", "no shape")]:
      var entry = base.copy
      entry.delete(field)
      check says in problemsOf(%*[entry], some(true))
    var zero = base.copy
    zero["samples"] = %0
    check "no samples" in problemsOf(%*[zero], some(true))
    var sideways = base.copy
    sideways["direction"] = %"up"
    check "not smaller or bigger" in problemsOf(%*[sideways])
    var long = base.copy
    long["extra"] = %('x'.repeat(benchmarkExtraMax + 1))
    check "extra is over" in problemsOf(%*[long], some(true))
    check "not a JSON array" in problemsOf(%*{"name": "wall"})
    check "no entries" in problemsOf(%*[])
    check "not JSON" in parseBenchFile("[", some(true)).problems.join()
