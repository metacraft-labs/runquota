## The memory-heavy grant rule: a request whose memory is at least the
## memory-heavy threshold is granted only when it FITS in the memory the host
## actually has free, and the host is NOT UNDER PRESSURE (reprobuild-pm
## `spec/Build-Engine-And-Scheduler.md` § "Memory pressure feedback", the
## 2026-11-28 amendment, RQE-M25).
##
## RunQuota's memory budget counts leases only. Memory used outside them --
## long-lived services, agent sessions, unleased compiles -- is invisible to
## it, so a lease that fits the budget can still exhaust the host. This rule
## bounds leases against what runs outside them; the budget still bounds them
## among themselves.
##
## Pure arithmetic over one `HostAvailableMemorySample`: the daemon takes the
## sample (`runquota_daemon.passMemorySample`) and this module judges it, so
## the rule is testable without a host whose memory a test cannot control.

import std/strutils

import runquota_core

type
  MemoryFitVerdict* = object
    allowed*: bool
    level*: MemoryPressureLevel
      ## `pressureLow`, `pressureWarning` or `pressureCritical`, of the
      ## memory judged available (after what this pass already granted).
    fits*: bool
      ## Rule 1 alone: available >= request + floor.
    usedPct*: float64
      ## Share of memory in use, total minus available, in percent.
    availableBytes*: uint64
      ## The sample's available memory less what the pass already granted.
    detail*: string
      ## The figures the decision was made on, for the "waiting on host
      ## memory" diagnostic.

proc gib*(bytes: uint64): string =
  ## `1.50 GiB`: the unit a person reads a host's memory in.
  formatFloat(float64(bytes) / float64(1'u64 shl 30), ffDecimal, 2) & " GiB"

proc pctText(value: float64): string =
  formatFloat(value, ffDecimal, 1) & "%"

proc saturatingAdd(a, b: uint64): uint64 =
  if a > high(uint64) - b: high(uint64) else: a + b

proc memoryLevel*(totalBytes, availableBytes: uint64;
                  warningPct, criticalPct: float64;
                  usedPct: var float64): MemoryPressureLevel =
  ## The host's level from the share of memory in use: warning AT OR ABOVE
  ## `warningPct`, critical ABOVE `criticalPct`, low below the warning share
  ## (the spec's wording, kept exactly: "at or above it the level is
  ## warning, and above `critical` critical").
  if totalBytes == 0'u64:
    usedPct = 100.0
    return pressureCritical
  let used = totalBytes - min(totalBytes, availableBytes)
  usedPct = float64(used) * 100.0 / float64(totalBytes)
  if usedPct > criticalPct: pressureCritical
  elif usedPct >= warningPct: pressureWarning
  else: pressureLow

proc levelName*(level: MemoryPressureLevel): string =
  case level
  of pressureLow: "low"
  of pressureWarning: "warning"
  of pressureCritical: "critical"
  of pressureUnavailable: "unavailable"

proc availableText(sample: HostAvailableMemorySample): string =
  ## How the available figure was made up, in the backend's own terms.
  if sample.source == "linux-proc-meminfo":
    result = "MemAvailable " & gib(sample.baseAvailableBytes)
    if sample.reclaimableCacheBytes > 0'u64:
      result.add(" + ZFS ARC above c_min " & gib(sample.reclaimableCacheBytes))
  elif sample.source == "macos-host-statistics":
    result = "free + inactive + purgeable pages"
  else:
    result = sample.source

proc judgeMemoryFit*(sample: HostAvailableMemorySample;
                     requestBytes, grantedInPassBytes, floorBytes: uint64;
                     warningPct, criticalPct: float64): MemoryFitVerdict =
  ## Both rules, from one sample. `grantedInPassBytes` is the memory of the
  ## leases this admission pass has already granted after (or with) the same
  ## sample: their trees have not started, so the sample still counts their
  ## memory as free, and it is taken off here.
  ##
  ## A sample that could not be taken (`not sample.ok`) is not judged here:
  ## the daemon treats it as an unavailable pressure signal, as it always
  ## has (`pressureRequired` decides).
  doAssert sample.ok
  let granted = min(sample.availableBytes, grantedInPassBytes)
  result.availableBytes = sample.availableBytes - granted
  let needed = saturatingAdd(requestBytes, floorBytes)
  result.fits = result.availableBytes >= needed
  result.level = memoryLevel(sample.totalBytes, result.availableBytes,
    warningPct, criticalPct, result.usedPct)
  result.allowed = result.fits and result.level == pressureLow
  var why: seq[string] = @[]
  if not result.fits:
    why.add("does not fit")
  if result.level != pressureLow:
    why.add("level " & levelName(result.level))
  result.detail =
    (if why.len > 0: why.join(", ") & ": " else: "") &
    "available " & gib(result.availableBytes) & " (" & availableText(sample) &
    (if granted > 0'u64: ", less " & gib(granted) & " granted earlier in " &
      "this admission pass" else: "") &
    "), request " & gib(requestBytes) & ", floor " & gib(floorBytes) &
    "; " & pctText(result.usedPct) & " of " & gib(sample.totalBytes) &
    " in use, level " & levelName(result.level) & " (warning from " &
    pctText(warningPct) & ", critical above " & pctText(criticalPct) &
    "); source " & sample.source
