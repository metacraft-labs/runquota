## The memory-heavy grant rule: a request whose memory is at least the
## memory-heavy threshold is granted only when it FITS in the memory the host
## actually has free, and the host is NOT UNDER PRESSURE.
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
import ./untouched_memory
export untouched_memory
when defined(linux):
  import runquota_host_linux
elif defined(macosx):
  import runquota_host_macos
else:
  import runquota_host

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
    result = "free + file-backed + purgeable pages"
  else:
    result = sample.source

proc sampleHostMemory*(procRoot: string): HostAvailableMemorySample =
  ## One reading of the host's available memory: one read of
  ## `<procRoot>/meminfo` (and of `arcstats` on a ZFS host) on Linux, one
  ## `host_statistics64` call on macOS. No process is started.
  when defined(linux):
    sampleLinuxAvailableMemory(procRoot)
  elif defined(macosx):
    discard procRoot
    sampleMacosAvailableMemory()
  else:
    discard procRoot
    unavailableMemorySample("host", "no host memory backend on this platform")

proc saturatingSub(a, b: uint64): uint64 =
  if a > b: a - b else: 0'u64

proc untouchedClause(untouched: UntouchedMemory): string =
  ## ", less 11.00 GiB reserved but not yet used by 1 lease", or "".
  if untouched.bytes == 0'u64:
    return ""
  ", less " & gib(untouched.bytes) & " reserved but not yet used by " &
    $untouched.leases & (if untouched.leases == 1: " lease" else: " leases")

proc judgeMemoryFit*(sample: HostAvailableMemorySample;
                     requestBytes, grantedInPassBytes, floorBytes: uint64;
                     warningPct, criticalPct: float64;
                     setAsideBytes = 0'u64;
                     untouched = UntouchedMemory()): MemoryFitVerdict =
  ## Both rules, from one sample. `grantedInPassBytes` is the memory of the
  ## leases this admission pass has already granted after (or with) the same
  ## sample: their trees have not started, so the sample still counts their
  ## memory as free, and it is taken off here.
  ##
  ## A sample that could not be taken (`not sample.ok`) is not judged here:
  ## the daemon treats it as an unavailable pressure signal, as it always
  ## has (`pressureRequired` decides).
  ##
  ## `setAsideBytes` is memory set aside in this pass for OTHER starved
  ## memory-heavy requests whose shortfall RunQuota can cure: it is taken
  ## off too.
  ##
  ## `untouched` is the memory held leases have reserved but not yet used
  ## (`untouched_memory`): the sample counts it as free, and it is not. It
  ## is taken off what fits (rule 1), not off the level (rule 2), which is
  ## how full the host is now.
  doAssert sample.ok
  let granted = min(sample.availableBytes, grantedInPassBytes)
  let setAside = min(sample.availableBytes - granted, setAsideBytes)
  let notYetUsed = min(sample.availableBytes - granted - setAside,
    untouched.bytes)
  result.availableBytes = sample.availableBytes - granted - setAside -
    notYetUsed
  let needed = saturatingAdd(requestBytes, floorBytes)
  result.fits = result.availableBytes >= needed
  # THE LEVEL IS THE SAMPLE'S, before anything is set aside (less only what
  # this pass has granted, whose trees have not started): a set-aside
  # decides what fits, not how full the host is.
  result.level = memoryLevel(sample.totalBytes,
    sample.availableBytes - granted, warningPct, criticalPct, result.usedPct)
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
    (if setAside > 0'u64: ", less " & gib(setAside) & " set aside for " &
      "starved memory-heavy requests" else: "") &
    untouchedClause(untouched) &
    "), request " & gib(requestBytes) & ", floor " & gib(floorBytes) &
    "; " & pctText(result.usedPct) & " of " & gib(sample.totalBytes) &
    " in use, level " & levelName(result.level) & " (warning from " &
    pctText(warningPct) & ", critical above " & pctText(criticalPct) &
    "); source " & sample.source

proc judgeLightFit*(sample: HostAvailableMemorySample;
                    requestBytes, grantedInPassBytes, setAsideBytes: uint64;
                    setAsideFor = ""; heldTooLong = false;
                    untouched = UntouchedMemory()): MemoryFitVerdict =
  ## A request BELOW the memory-heavy threshold, in a pass where memory has
  ## been set aside for a starved memory-heavy request (`setAsideFor` names
  ## the leases and sizes, for the reason): it must fit
  ## what is left of the pass's sample after the pass's grants and that
  ## reservation (the reservation already holds the floor, so none is added
  ## here, and the levels are the heavy rule's alone). Without this, lighter
  ## requests would keep taking the memory the held request waits for.
  ##
  ## `heldTooLong`: it has been held by set-asides for a full max-wait
  ## already, and is judged against the sample alone (`setAsideBytes` 0);
  ## the reason says so rather than naming a set-aside of nothing.
  ##
  ## `untouched`: memory held leases have reserved but not yet used, taken
  ## off as in `judgeMemoryFit`.
  doAssert sample.ok
  let left = saturatingSub(saturatingSub(saturatingSub(sample.availableBytes,
    grantedInPassBytes), setAsideBytes), untouched.bytes)
  result.availableBytes = left
  result.fits = left >= requestBytes
  result.allowed = result.fits
  result.level = pressureLow
  result.detail =
    (if result.fits: "" else: "does not fit: ") &
    gib(left) & " left of available " & gib(sample.availableBytes) &
    " after " & gib(grantedInPassBytes) & " granted in this admission pass" &
    untouchedClause(untouched) &
    (if heldTooLong:
      " (held by set-asides for a full max-wait already, so judged " &
        "against the sample alone)"
    else:
      " and " & gib(setAsideBytes) & " set aside for " &
        (if setAsideFor.len > 0: setAsideFor
          else: "a starved memory-heavy request")) &
    ", request " & gib(requestBytes) & "; source " & sample.source
