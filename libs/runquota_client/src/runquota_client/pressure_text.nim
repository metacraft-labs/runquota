## Build-wait pressure as a person reads it: the daemon's `PressureAnswer`
## JSON rendered as text. Shared by `runquota pressure` and by other
## clients' own commands (Reprobuild's `repro pressure`), so both print the
## same thing.

import std/[json, strutils]

import runquota_core/byte_sizes
import ./queued_reason

proc fixed(value: float64; digits = 2): string =
  formatFloat(value, ffDecimal, digits)

proc secondsOf(micros: BiggestInt): string =
  fixed(float64(micros) / 1e6, 1) & " s"

proc averageLine(node: JsonNode): string =
  "avg10=" & fixed(node{"avg10"}.getFloat) &
    " avg60=" & fixed(node{"avg60"}.getFloat) &
    " avg300=" & fixed(node{"avg300"}.getFloat) &
    " total=" & secondsOf(node{"total_micros"}.getBiggestInt)

proc scopeLines(title: string; node: JsonNode): seq[string] =
  let wall = node{"wall_micros"}.getBiggestInt
  let some = node{"some"}{"total_micros"}.getBiggestInt
  var share = ""
  if wall > 0:
    share = " (" & fixed(100.0 * float64(some) / float64(wall), 1) &
      "% of reported wall time)"
  result.add(title & ": " & $node{"reports"}.getBiggestInt & " reports over " &
    secondsOf(wall) & share)
  if node{"queue_only_reports"}.getBiggestInt > 0:
    result.add("  queue only: " & $node{"queue_only_reports"}.getBiggestInt &
      " reports had no expected duration, so they count queue waits only")
  result.add("  some  " & averageLine(node{"some"}))
  result.add("  full  " & averageLine(node{"full"}))
  var waits: seq[string]
  for kind, figures in node{"waits"}.pairs:
    let count = figures{"count"}.getBiggestInt
    if count == 0:
      continue
    waits.add(kind & " " & $count & " (" &
      fixed(float64(figures{"sum_millis"}.getBiggestInt) / 1000.0, 1) &
      " s, " & $figures{"long_waits"}.getBiggestInt & " long)")
  result.add("  waits of 1 s or more: " &
    (if waits.len == 0: "none" else: waits.join(", ")))

proc durationText(millis: BiggestInt): string =
  let minutes = millis div 60_000
  if minutes < 1: $(millis div 1000) & " s"
  elif minutes < 120: $minutes & " min"
  else: $(minutes div 60) & " h"

proc leaseUseLines(use: JsonNode): seq[string] =
  ## Who holds memory without using it. One line per running lease, the
  ## largest unused memory first, and then what the words do not say.
  if use.kind != JObject:
    return @["leases' use: not read on this system"]
  if use["leases"].len == 0:
    return @["leases' use: no lease is running"]
  result.add("leases, the largest unused memory first:")
  var words: seq[string]
  for lease in use["leases"]:
    let word = lease{"state"}.getStr
    words.add(word)
    let used = lease{"used_bytes"}
    var line = "  lease " & $lease{"lease_id"}.getBiggestInt & " " &
      word.replace('_', ' ') & ": holds " &
      formatBinaryBytes(uint64(lease{"reserved_bytes"}.getBiggestInt)) &
          ", uses " &
      (if used.isNil or used.kind != JInt: "unknown"
        else: formatBinaryBytes(uint64(used.getBiggestInt)))
    let cpu = lease{"cpu_millis"}
    if not cpu.isNil and cpu.kind == JInt:
      line.add(", " & fixed(float64(cpu.getBiggestInt) / 1000.0, 1) &
        " s of CPU in the last " &
        durationText(lease{"cpu_window_millis"}.getBiggestInt))
    let age = lease{"age_millis"}
    line.add((if age.isNil or age.kind != JInt:
      ", started before this service did, "
    else: ", started " & durationText(age.getBiggestInt) & " ago, ") &
      (if lease{"other_owner"}.getBool: "another owner's"
        else: printable(lease{"label"}.getStr)))
    result.add(line)
  if not use{"cpu_measured"}.getBool:
    result.add("  The CPU time is off (runquotad --measurement " &
      "lease-cpu=on), so no lease can be called idle or working.")
  if "frozen" in words or "stopped" in words:
    result.add("  frozen, stopped: it may hold its lease on purpose. Ask its " &
      "owner before you continue or end it.")
  if "idle" in words:
    result.add("  idle: almost no CPU time. It may still wait for a GPU, the " &
      "network or a server. Ask its owner before you end it.")
  if "unknown" in words:
    result.add("  unknown: a figure is missing, or work of it may run where " &
      "this report does not look.")
  if "not_visible" in words:
    result.add("  not visible: small and without CPU time. It may only wait " &
      "for work done elsewhere, such as a systemd unit.")

proc renderPressureText*(answer: string): string =
  ## The answer as text: the host, then each group and open session that
  ## has reported. Averages are held-up time per second of wall time
  ## (summed over the invocations of a group or the host); "long" counts
  ## waits at or over the daemon's long-wait threshold. Raises
  ## `JsonParsingError` / `KeyError` on an answer it cannot read.
  let root = parseJson(answer)
  var lines: seq[string]
  lines.add("long-wait threshold: " &
    fixed(float64(root{"long_wait_millis"}.getBiggestInt) / 1000.0, 0) & " s")
  if root.hasKey("host"):
    lines.add(scopeLines("host", root["host"]))
  if root.hasKey("groups"):
    if root["groups"].len == 0:
      lines.add("groups: none has reported")
    for group in root["groups"]:
      # ANOTHER OWNER'S GROUP carries its figures only (`other_owner`, no
      # name and no `owner_uid`): the daemon names it only to its owner or
      # a host administrator.
      if group{"other_owner"}.getBool:
        lines.add(scopeLines("group of another owner", group))
        continue
      let ownerNode = group{"owner_uid"}
      let owner =
        if not ownerNode.isNil and ownerNode.kind == JInt:
          "uid " & $ownerNode.getInt
        else: "owner unknown"
      lines.add(scopeLines("group " & group{"name"}.getStr & " (" & owner &
        ")", group))
  if root.hasKey("sessions"):
    for session in root["sessions"]:
      if session{"other_owner"}.getBool:
        lines.add(scopeLines("session of another owner", session))
        continue
      lines.add(scopeLines("session " & $session{"session_id"}.getBiggestInt &
        " " & session{"name"}.getStr & " (group " & session{"group"}.getStr &
        ")", session))
  if root.hasKey("classes"):
    for class in root["classes"]:
      let leaseWaits = class{"lease_waits"}
      var title = "class " & class{"name"}.getStr
      if not class{"configured"}.getBool:
        title.add(" (no reservation)")
      lines.add(scopeLines(title, class))
      if not leaseWaits.isNil:
        lines.add("  leases granted: " & $leaseWaits{"grants"}.getBiggestInt &
          ", queued " & fixed(float64(
            leaseWaits{"wait_total_millis"}.getBiggestInt) / 1000.0, 1) &
          " s in all, longest " & fixed(float64(
            leaseWaits{"wait_max_millis"}.getBiggestInt) / 1000.0, 1) & " s")
  if root.hasKey("lease_use"):
    lines.add(leaseUseLines(root["lease_use"]))
  if root{"reports_refused"}.getBiggestInt > 0:
    lines.add("reports refused: " & $root{"reports_refused"}.getBiggestInt)
  lines.join("\n")
