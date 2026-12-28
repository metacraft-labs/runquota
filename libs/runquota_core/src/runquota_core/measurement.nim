## Measurement switches: one name per measurement RunQuota takes, and one
## spelling for turning each of them on or off.
##
## WHY A REGISTRY. Every figure RunQuota records about a build costs the build
## something: a daemon thread writing rows, a client walking `/proc` while it
## waits for its child, a profile sampled at a cadence. The budget for all of
## that together is one percent of the build's wall time and CPU time, and the
## overhead gate (`benchmarks/lib/runquota_overhead_gate.nim`) is what checks
## it. The gate can only check a measurement it can turn off, and it can only
## attribute a cost to one measurement if each can be turned off on its own.
## So every measurement is named here, once, and both the daemon flag and the
## client environment variable are parsed by the one parser below.
##
## WHO TAKES WHAT. A measurement is taken either by `runquotad` or by the
## client that launched the process tree (Reprobuild, `runquota acquire`), and
## the switch lives where the measurement is taken:
##
## * daemon-side measurements: `runquotad --measurement NAME=on|off[,...]`;
## * client-side measurements: the `RUNQUOTA_MEASUREMENT` environment variable,
##   same value syntax, read by `runquota_process` at every launch.
##
## Either spelling accepts every name, so one value can be handed to both
## sides; a switch for the other side's measurement is accepted and has no
## effect there. `all=on` / `all=off` sets every measurement, and later entries
## override earlier ones, so `all=off,capture=on` reads as written.
##
## NOT YET IMPLEMENTED IS A STATE, NOT AN ABSENCE. Measurements later work
## will add (profiles, pressure reports, sizing data, metrics export) are
## registered now, with `implemented = false`. Their switches parse and do
## nothing, and the gate reports them as not measured rather than as measured
## and free. A measurement becomes real by flipping its row here and honouring
## its switch where it is taken; no spelling changes.
##
## Static-helper library rules apply (no `ref` types): this module is imported
## by `runquota_process`, which compiles as a static library.

import std/[atomics, os, strutils]

type
  Measurement* = enum
    ## Every measurement RunQuota takes or will take. The string is the
    ## spelling used by every switch.
    measureCapture = "capture"
      ## Daemon: the observation store's execution rows, extension rows and
      ## self-report intake. `--no-write-stats` is the older spelling of
      ## `capture=off`.
    measureAmbientSampling = "ambient-sampling"
      ## Daemon: the host-wide ambient load sampler.
      ## `--ambient-sample-interval-millis 0` is the older spelling of
      ## `ambient-sampling=off`.
    measureTreeSampling = "tree-sampling"
      ## Client: the launching client's samples of its child tree's resident
      ## memory and process count while it waits for the child, which become
      ## the finish's peak memory and process count.
    measureProfiles = "profiles"
      ## Client: CPU profiles of the launched tree, sent with the finish.
    measurePressureReports = "pressure-reports"
      ## Client: build-wait pressure counters, sent to the daemon.
    measureSizingData = "sizing-data"
      ## Client: the memory profile and the `after` declarations sizing
      ## replay needs. The tree's IO bytes are not behind it: every finish
      ## carries them, from the wait the launcher performs anyway. Project and entry point are
      ## declarations made once per session and are not behind it.
    measureMetricsExport = "metrics-export"
      ## Daemon: the periodic metrics text file for capacity tools.
    measureIoPressure = "io-pressure"
      ## Daemon: the host I/O pressure signal behind the I/O admission gate
      ## (Linux PSI `some` avg10 of `/proc/pressure/io`, the macOS IOKit
      ## block-storage busy share, Windows `% Idle Time`). Off, the signal
      ## is never read and the I/O gate holds nothing.
    measureFleetShip = "fleet-ship"
      ## Daemon: the ship journal's appends in the writer's transaction and
      ## the fleet export (docs/database.md). On by default, but it does
      ## nothing unless the host file has a `[fleet]` table.
    measureIoSeries = "io-series"
      ## Client: the tree's I/O series (bytes per profile interval) and its
      ## block-I/O wait, read beside the CPU reading at the profile cadence
      ## (one `/proc/<pid>/io` read per member on Linux), sent with the
      ## finish and folded into the learned I/O class.
    measureMemoryNeed = "memory-need"
      ## Client: what the tree's cgroup leaf holds that the kernel cannot
      ## take back at once, read four times in the first second and then
      ## once a second, and the leaf's peaks at the end (Linux; inert
      ## elsewhere, and for a tree without a leaf of its own).
    measureMemoryPressure = "memory-pressure"
      ## Daemon: the host memory pressure signal behind the memory-pressure
      ## admission gate (Linux PSI `full` avg10 of `/proc/pressure/memory`).
      ## Off, the signal is never read and the gate holds nothing. Linux
      ## only: on any other OS the daemon refuses it.
    measureLeaseCpu = "lease-cpu"
      ## Daemon: the CPU time of each running lease's tree, read once a
      ## minute and kept for ten, for `runquota pressure` (Linux; inert
      ## elsewhere). No admission decision reads it.

  MeasurementSide* = enum
    ## Where a measurement is taken, and therefore where its switch is read.
    measuredByDaemon = "daemon"
    measuredByClient = "client"

  MeasurementInfo* = object
    side*: MeasurementSide
    implemented*: bool
      ## False until the measurement exists. Its switch parses and does
      ## nothing; the overhead gate reports it as not measured.
    defaultOn*: bool
      ## Whether it is taken when no switch names it. A measurement that has
      ## not passed the overhead gate is off by default, unless an operator
      ## decision turns it on before the gate passes (``capture`` and
      ## ``profiles``), in which case the gate still measures it.

  MeasurementSet* = set[Measurement]
    ## The measurements that are ON.

const
  measurementEnvVar* = "RUNQUOTA_MEASUREMENT"
    ## The client-side switch. Same value syntax as `runquotad --measurement`.

  measurementRegistry*: array[Measurement, MeasurementInfo] = [
    # IMPLEMENTED, AND ON BY DEFAULT before a gate run passes with it on, by
      # the operator's decision of 2026-12-04: a store that is empty when its
      # history is first needed is the larger cost. The overhead gate still
      # measures it, and a measured cost is work to do, not a reason to turn
      # the default off. `capture=off` or `--no-write-stats` turns it off.
    measureCapture: MeasurementInfo(side: measuredByDaemon, implemented: true,
      defaultOn: true),
    # On by default. It writes into the observation store, so it samples
    # only while `capture` is on.
    measureAmbientSampling: MeasurementInfo(side: measuredByDaemon,
      implemented: true, defaultOn: true),
    # IMPLEMENTED, AND OFF BY DEFAULT: the overhead gate measured it above
    # the budget. With it off a finish still carries the largest single
    # process's peak memory (`ru_maxrss`) from the completion totals.
    measureTreeSampling: MeasurementInfo(side: measuredByClient,
      implemented: true, defaultOn: false),
    # IMPLEMENTED (Linux, macOS), AND ON BY DEFAULT with `capture`, by the
    # same decision; the gate still measures it. A platform without
    # profiles takes none, with the switch on or off.
    measureProfiles: MeasurementInfo(side: measuredByClient,
      implemented: true, defaultOn: true),
    # IMPLEMENTED, AND OFF BY DEFAULT until the overhead gate passes with
    # it on: the launching client's build-wait pressure reports
    # (Reprobuild's engine, `runquota run`, `runquota jobserver`).
    measurePressureReports: MeasurementInfo(side: measuredByClient,
      implemented: true, defaultOn: false),
    # IMPLEMENTED (Linux, macOS), AND OFF BY DEFAULT until the overhead gate passes
    # with it on: the launcher reads its tree at the profile cadence for a
    # memory profile, and Reprobuild sends each action's `after` list. (The
    # root's IO counters, read once at its exit, are no longer behind it.)
    measureSizingData: MeasurementInfo(side: measuredByClient,
      implemented: true, defaultOn: false),
    # IMPLEMENTED, AND OFF BY DEFAULT: the daemon writes the file only
    # where `runquotad --metrics-textfile PATH` names one.
    measureMetricsExport: MeasurementInfo(side: measuredByDaemon,
      implemented: true, defaultOn: false),
    # IMPLEMENTED, AND OFF BY DEFAULT until the overhead gate passes with
    # it on: one file or counter read per admission pass that has an
    # I/O-heavy request to judge, at most every 500 ms.
    measureIoPressure: MeasurementInfo(side: measuredByDaemon,
      implemented: true, defaultOn: false),
    # IMPLEMENTED, AND ON BY DEFAULT WHEREVER THE HOST SHIPS: the journal
    # is kept only while the host file has a `[fleet]` table, so on any
    # other host the switch does nothing. Like capture, it is on before a
    # gate run has passed with it on: the fleet's history cannot be
    # captured retroactively, and a measured cost is work to reduce.
    measureFleetShip: MeasurementInfo(side: measuredByDaemon,
      implemented: true, defaultOn: true),
    # IMPLEMENTED, AND OFF BY DEFAULT until the overhead gate passes with
    # it on: one more read per member per profile interval.
    measureIoSeries: MeasurementInfo(side: measuredByClient,
      implemented: true, defaultOn: false),
    # IMPLEMENTED (Linux), AND OFF BY DEFAULT until the overhead gate passes
    # with it on: three small files of the tree's own leaf per reading.
    measureMemoryNeed: MeasurementInfo(side: measuredByClient,
      implemented: true, defaultOn: false),
    # IMPLEMENTED (Linux), AND OFF BY DEFAULT until the overhead gate passes
    # with it on: one file read per admission pass that has a new top-level
    # request to judge, at most every 500 ms.
    measureMemoryPressure: MeasurementInfo(side: measuredByDaemon,
      implemented: true, defaultOn: false),
    # IMPLEMENTED (Linux), AND OFF BY DEFAULT until the overhead gate passes
    # with it on: one small file per lease and minute, or one walk of its
    # process tree where it has no cgroup of its own.
    measureLeaseCpu: MeasurementInfo(side: measuredByDaemon,
      implemented: true, defaultOn: false),
  ]

proc defaultMeasurements*(): MeasurementSet =
  ## The measurements that are on when no switch is given.
  for m in Measurement:
    if measurementRegistry[m].defaultOn:
      result.incl(m)

proc implementedMeasurements*(): MeasurementSet =
  ## The measurements that exist and can therefore cost anything.
  for m in Measurement:
    if measurementRegistry[m].implemented:
      result.incl(m)

proc parseMeasurementName*(text: string; m: var Measurement): bool =
  ## Exact, lower-case spellings only, like every other RunQuota enum switch:
  ## a misspelt name is a refusal rather than a silently ignored switch.
  for candidate in Measurement:
    if text == $candidate:
      m = candidate
      return true
  false

proc measurementNames*(): string =
  ## Every accepted name, for diagnostics.
  var names: seq[string]
  for m in Measurement:
    names.add($m)
  names.join(", ")

proc applyMeasurementSwitches*(text: string; measurements: var MeasurementSet;
                               explicitOn, explicitOff: var MeasurementSet):
                               string =
  ## Apply `NAME=on|off[,NAME=on|off...]` to `measurements`, left to right.
  ## Returns "" on success, or why the text was refused; on refusal
  ## `measurements` is left exactly as it was, so a half-applied switch can
  ## never take effect. `explicitOn` / `explicitOff` collect what the text
  ## named (a later entry for the same name replaces an earlier one), so a
  ## caller with an older spelling of the same switch can refuse a
  ## contradiction instead of letting argument order decide.
  var working = measurements
  var namedOn = explicitOn
  var namedOff = explicitOff
  let trimmed = text.strip()
  if trimmed.len == 0:
    return "an empty measurement switch; expected NAME=on|off, NAME one " &
      "of all, " & measurementNames()
  for rawEntry in trimmed.split(','):
    let entry = rawEntry.strip()
    let eq = entry.find('=')
    if eq <= 0 or eq == entry.len - 1:
      return "measurement switch '" & entry & "' is not NAME=on|off"
    let name = entry[0 ..< eq].strip()
    let value = entry[eq + 1 .. ^1].strip()
    var on: bool
    case value
    of "on": on = true
    of "off": on = false
    else:
      return "measurement switch '" & entry & "': the value must be on " &
        "or off, got '" & value & "'"
    if name == "all":
      for m in Measurement:
        if on:
          working.incl(m)
          namedOn.incl(m)
          namedOff.excl(m)
        else:
          working.excl(m)
          namedOff.incl(m)
          namedOn.excl(m)
      continue
    var m: Measurement
    if not parseMeasurementName(name, m):
      return "unknown measurement '" & name & "'; expected all, " &
        measurementNames()
    if on:
      working.incl(m)
      namedOn.incl(m)
      namedOff.excl(m)
    else:
      working.excl(m)
      namedOff.incl(m)
      namedOn.excl(m)
  measurements = working
  explicitOn = namedOn
  explicitOff = namedOff
  ""

proc applyMeasurementSwitches*(text: string;
                               measurements: var MeasurementSet): string =
  ## As above, for a caller that does not need to know what was named.
  var namedOn, namedOff: MeasurementSet
  applyMeasurementSwitches(text, measurements, namedOn, namedOff)

proc formatMeasurementSwitches*(measurements: MeasurementSet): string =
  ## The switch text that reproduces `measurements` exactly, every name
  ## spelt out: what the overhead gate hands to both sides, and what a
  ## report prints so a reader sees the state without knowing the defaults.
  var parts: seq[string]
  for m in Measurement:
    parts.add($m & "=" & (if m in measurements: "on" else: "off"))
  parts.join(",")

proc measurementsJson*(measurements: MeasurementSet): string =
  ## `{"capture":"on",...}` over every registered measurement, with the
  ## not-yet-implemented ones reported as such rather than as on or off.
  result = "{"
  var first = true
  for m in Measurement:
    if not first:
      result.add(',')
    first = false
    let state =
      if not measurementRegistry[m].implemented: "not-implemented"
      elif m in measurements: "on"
      else: "off"
    result.add("\"" & $m & "\":\"" & state & "\"")
  result.add('}')

proc clientMeasurementsFrom*(value: string; problem: var string):
    MeasurementSet =
  ## The client-side measurement set for an environment value: the defaults
  ## with `value` applied. An unset (empty) value is the defaults. A value
  ## that does not parse yields the defaults and says why in `problem`; the
  ## caller decides whether to warn. A client does not refuse to run a build
  ## over a malformed measurement switch, because the switch governs
  ## bookkeeping about the work, never the work.
  problem = ""
  result = defaultMeasurements()
  if value.len == 0:
    return
  var parsed = result
  problem = applyMeasurementSwitches(value, parsed)
  if problem.len == 0:
    result = parsed

var malformedSwitchReported: Atomic[bool]
  ## Set once a malformed `RUNQUOTA_MEASUREMENT` has been reported, so a build
  ## of a thousand actions says it once rather than a thousand times.

proc clientMeasurements*(): MeasurementSet =
  ## The client-side measurement set from `RUNQUOTA_MEASUREMENT`. Read at
  ## every call, which is once per launch: an environment lookup is far
  ## below anything a launch costs, and caching it would make a test that
  ## changes the variable between launches see a stale answer.
  var problem: string
  result = clientMeasurementsFrom(getEnv(measurementEnvVar, ""), problem)
  if problem.len > 0 and not malformedSwitchReported.exchange(true):
    try:
      stderr.writeLine("runquota: ignoring " & measurementEnvVar & ": " &
        problem & "; using the default measurements")
    except IOError:
      discard
