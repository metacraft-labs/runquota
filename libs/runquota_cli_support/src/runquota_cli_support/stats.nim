## `runquota stats` — four verbs over the observation store's read path.
##
## OVER THE SOCKET, ALWAYS. `runquotad` is the only sanctioned reader of
## the store (AGENTS.md, §"Boundaries"), and the inspection gate in
## `tests/unit/t_observation_store_reader_boundary.nim` enforces that for
## every file under `libs/` and `apps/` — including this one. Everything
## below goes through `runquota_client.queryStats`, which is why this
## module does not link the store library and must not.
##
## ---------------------------------------------------------------------
## WHY THERE ARE THREE VERBS AND NOT THIRTEEN
## ---------------------------------------------------------------------
##
## The surface this replaced had a verb per question — rank, rows,
## spread, compare — and every one of them was a guess about what
## somebody would want to know. The next question is always the one that
## is not there, and the usual answers to that are a filter grammar or a
## query language: both of them things a caller has to be TAUGHT, and
## documentation is a cost paid by every agent session that reads it.
##
## `export` avoids the whole category. It emits one JSON object per
## recorded execution, carrying every column the schema holds, and stops.
## Ranking, percentiles, before-and-after, bimodality and every question
## nobody has thought of yet are `jq` expressions over that, written by a
## caller who already knows `jq` and did not have to read anything of
## ours to use it. RunQuota ships facts; the caller does the analysis.
##
## `capture` stays because it is the one thing that is NOT general
## knowledge — whether this host is recording at all — and it is where
## documentation genuinely earns its keep. `top` stays because it answers
## the single most common question in one step and already worked.
##
## `summary` WAS ADDED BY DECISION, 2026-12-08, and it is the one place the
## rule above gives way. Three questions are asked of a key every time an
## agent works on it — what is its baseline, is it flaky, when did it last
## pass — and each was a `jq` program every session wrote again from the
## column list, at the cost of reading this documentation first. So
## `summary KEY` answers them, one line per hardware profile. It is
## computed HERE, from the same rows `export` returns, so the daemon still
## does no analysis and the protocol did not change; and because those
## rows are the newest `--limit` (at most 600), it says when that window
## binds. Anything else is still `export` and `jq`.
##
## ---------------------------------------------------------------------
## AN EMPTY RESULT MUST NEVER LOOK LIKE A HEALTHY ONE
## ---------------------------------------------------------------------
##
## The store's query layer early-returns an empty sequence when capture
## is off, so on a host whose state directory was never provisioned
## "which tests are slowest" answers *nothing* — and nothing reads exactly
## like "no slow tests".
##
## So every verb reports a `status` naming WHICH KIND of nothing it is,
## and the exit code separates the kinds:
##
##   0  `ok`                 rows came back
##   3  `no-data`            capture is on, the store simply has nothing
##      `unknown-key`        capture is on, this key has never been seen
##      `no-rows-in-scope`   rows exist, but not under the filters asked
##   4  `capture-off`        nothing has been recorded and nothing will be
##      `daemon-unreachable` no `runquotad` answered
##      `hub-unreachable`    `--fleet`: no fleet hub answered, or its answer
##                           could not be read
##      `denied`             the daemon (or the fleet hub) refused to
##                           answer, with a reason
##
## Three and four are different on purpose. Three is "the question has no
## answer"; four is "the instrument is not working". A caller that treats
## them alike will conclude from a broken instrument that the system is
## fast.
##
## FOR `export`, THE STATUS GOES TO STDERR AND THE ROWS TO STDOUT. A
## status line mixed into the NDJSON would break the `jq` pipe that is the
## entire point of the verb; an exit code and a stderr line break nothing
## and are visible to both a human and a script. `--json` is there for a
## caller that would rather have one self-describing document than a
## stream.

import std/[algorithm, json, math, strutils, tables, times]

from runquota_codec import jsonEscape
import runquota_core
from runquota_core/utf8_text import repairedUtf8
import runquota_protocol

type
  StatsVerb* = enum
    svCapture = "capture"
    svTop = "top"
    svExport = "export"
    svSummary = "summary"

  AnswerStatus* = enum
    asOk = "ok"
    asNoData = "no-data"
    asUnknownKey = "unknown-key"
    asNoRowsInScope = "no-rows-in-scope"
    asCaptureOff = "capture-off"
    asDaemonUnreachable = "daemon-unreachable"
    asHubUnreachable = "hub-unreachable"
      ## `--fleet`: no fleet hub answered, or its answer could not be read.
    asDenied = "denied"

  StatsOptions* = object
    verb*: StatsVerb
    statsKey*: string
    limit*: uint32
    allUsers*: bool
    allProfiles*: bool
    json*: bool
    fleet*: bool
      ## `--fleet`: ask the fleet hub's read API instead of this host's
      ## daemon.
    hosts*: seq[string]
      ## `--host NAME`, repeatable: fleet names. `--fleet` only.
    hardware*: string
      ## `--hardware ID`. `--fleet` only.
    repository*: string
      ## `--repository R`, a canonical remote. `--fleet` only.
    pool*: string
      ## `--pool hosts|all`: "" for none. `--fleet` only.

  ProfileGroup* = object
    ## `top` only. Rankings are computed per hardware profile and are
    ## never pooled: the same command on a laptop and on a 64-core builder
    ## is not the same measurement, and a CLI that flattened the groups
    ## would undo that at the last possible moment.
    profile*: ProfileIdentityWire
    rankings*: seq[KeyRankingWire]

  SummaryOutcome* = object
    startedAtUnixMillis*: int64
    gitCommit*: string
      ## "" where the run recorded none.
    termination*: string
    exitStatus*: int64

  ProfileSummary* = object
    ## `summary` only: one hardware profile's answer, never pooled with
    ## another's, for the same reason a ranking is not.
    profile*: ProfileIdentityWire
    runs*: int
    completeRuns*: int
    timedRuns*: int
      ## How many of `runs` the durations below are over
      ## (`durationIsTheRuns`).
    durationsPresent*: bool
      ## False when `timedRuns` is 0.
    p50Millis*, p90Millis*, maxMillis*: int64
    peakPresent*: bool
    peakRssBytes*: int64
    needRuns*: int
      ## The runs whose need was read to their end: only those count for
      ## `needBytes`, the largest of them. 0: unknown, never "needs nothing".
    needBytes*: int64
    leafPeakPresent*: bool
    leafPeakBytes*: int64
      ## The largest peak of a run's own cgroup, page cache included.
    ended*: OrderedTable[string, int]
      ## `ok` (exited 0), `failed` (exited non-zero), then each other
      ## termination by name.
    lastPassPresent*, lastFailPresent*: bool
    lastPass*, lastFail*: SummaryOutcome

  StatsAnswerView* = object
    ## THE ONE VALUE EVERY RENDERER CONSUMES, so "the JSON says something
    ## the text does not" is not a bug that can be written.
    verb*: StatsVerb
    statsKey*: string
    status*: AnswerStatus
    captureEnabled*: bool
    scopeApplied*: StatsScopeWire
    spanApplied*: ProfileSpanWire
    ownerUidPresent*: bool
    ownerUid*: uint64
    diagnostic*: Diagnostic
    caveats*: seq[string]
    groups*: seq[ProfileGroup]
    rows*: seq[string]
      ## `export` only: one JSON object per execution, rendered by the
      ## daemon (the only reader that knows the schema's column types) and
      ## carried through here without being parsed. A CLI that re-parsed
      ## them would be a second opinion about their shape.
    probeRowCount*: int
    summaries*: seq[ProfileSummary]
      ## `summary` only.
    rowsRead*: int
    limit*: uint32
      ## `summary` only: the export rows read, and the window asked for.
    fleet*: bool
      ## Answered by the fleet hub, not this host's daemon.
    hostNames*: OrderedTable[string, string]
      ## `--fleet` only: `host_id` to fleet name.
    pool*: string
      ## `--fleet` only: what was pooled (`hosts`, `all`), "" for nothing.
    pooledHostIds*, pooledHardwareIds*: seq[string]
      ## `--fleet` only: what a pooled answer combined.

const
  MaxSummaryLimit* = 600'u32
    ## The `export` ceiling, which `summary` reads through.
  SummaryOutcomeNames* = ["ok", "failed", "signalled", "timeout",
    "oom_killed", "cap_exceeded", "refused"]

  CaptureOffCaveat* =
    "capture is OFF on this daemon: nothing has been recorded and nothing " &
    "will be. This is NOT an empty result — it is an absent instrument. " &
    "It was turned off ('runquotad --measurement capture=off' or " &
    "--no-write-stats), or the store would not open; the daemon's " &
    "startup report says which."
  RankingSpreadCaveat* =
    "a ranking is total, count and max only, and it SUMS across capture " &
    "grades. For anything else — percentiles, before-and-after, the grade " &
    "of each row — use 'runquota stats export' and jq."
  MultiProfileCaveat* =
    "the profiles below are separate answers and are never combined: the " &
    "same work on different hardware is not the same measurement."
  ExportLimitCaveat* =
    "this is the newest --limit rows and there is no older page: the " &
    "protocol carries a row limit but no time cursor, so a deeper history " &
    "needs a larger --limit, not a second call."

proc exitCode*(status: AnswerStatus): int =
  ## Three means "no answer"; four means "no instrument". A caller that
  ## collapses them concludes from a broken store that the build is fast.
  case status
  of asOk: 0
  of asNoData, asUnknownKey, asNoRowsInScope: 3
  of asCaptureOff, asDaemonUnreachable, asHubUnreachable, asDenied: 4

# ---------------------------------------------------------------------------
# Building the view from what came back
# ---------------------------------------------------------------------------

proc profileKey(profile: ProfileIdentityWire): string =
  ## A group is one HOST and one HARDWARE identity. Locally every row is
  ## this host's, so the host changes nothing; over the fleet store two
  ## hosts on identical hardware share a `hardware_id` and are still two
  ## answers unless pooling is asked for by name, so the host is part of
  ## the key.
  profile.hostId & "\0" & (if profile.profileIdPresent: profile.profileId
    else: "")

proc profileLabel*(profile: ProfileIdentityWire): string

proc groupLabel*(view: StatsAnswerView; profile: ProfileIdentityWire): string =
  ## A group's heading. A fleet answer names the host by its fleet name
  ## beside its id; a pooled group says what it pooled rather than reading
  ## like a row whose hardware was never established.
  if view.fleet and view.pool == "all":
    return "POOLED across every host and hardware identity (--pool all)"
  if view.fleet and view.pool == "hosts":
    return "POOLED across hosts on " & (if profile.profileIdPresent:
      "profile " & profile.profileId else: "unknown hardware") &
      (if profile.cpuModel.len > 0: " — " & profile.cpuModel else: "") &
      " (--pool hosts)"
  result = profileLabel(profile)
  if view.fleet and view.hostNames.getOrDefault(profile.hostId).len > 0:
    result.add(" (" & view.hostNames[profile.hostId] & ")")

proc profileLabel*(profile: ProfileIdentityWire): string =
  var parts: seq[string] = @[]
  parts.add(
    if profile.profileIdPresent and profile.profileId.len > 0:
      "profile " & profile.profileId
    else:
      "profile UNKNOWN (this row's hardware was never established)")
  if profile.cpuModel.len > 0:
    parts.add(profile.cpuModel)
  if profile.logicalCores > 0'u64:
    parts.add($profile.logicalCores & " logical cores")
  if profile.hostId.len > 0:
    parts.add("host " & profile.hostId)
  parts.join(" — ")

proc baseView(verb: StatsVerb; options: StatsOptions;
              response: StatsResponseMessage): StatsAnswerView =
  StatsAnswerView(
    verb: verb, statsKey: options.statsKey, status: asOk,
    captureEnabled: response.captureEnabled,
    scopeApplied: response.scopeApplied,
    spanApplied: response.spanApplied,
    ownerUidPresent: response.ownerUidPresent,
    ownerUid: response.ownerUid,
    diagnostic: response.diagnostic,
    caveats: @[], groups: @[], rows: @[], probeRowCount: 0)

proc classify(view: var StatsAnswerView; hasRows: bool; keyNamed: bool;
              probeRows: int; fleet = false) =
  ## THE ORDER IS THE POINT. Capture first, because a store that was never
  ## opened cannot have "no rows"; then the daemon's own refusal, because a
  ## denied query has not looked; then rows; and only then the two flavours
  ## of nothing, told apart by the probe.
  if not view.captureEnabled:
    view.status = asCaptureOff
    view.caveats.add(CaptureOffCaveat)
    return
  if view.diagnostic.code != diagOk:
    view.status = asDenied
    return
  if hasRows:
    view.status = asOk
    return
  view.probeRowCount = probeRows
  if probeRows > 0 and fleet:
    view.status = asNoRowsInScope
    view.caveats.add(
      "the filters applied here found nothing, but at least " & $probeRows &
      " row(s) for this key exist in the fleet store — retry without " &
      "--host, --hardware or --repository.")
  elif probeRows > 0:
    view.status = asNoRowsInScope
    view.caveats.add(
      "the filters applied here found nothing, but at least " & $probeRows &
      " row(s) for this query exist on the host under a wider scope or " &
      "another hardware profile — retry with --all-profiles, or with " &
      "--all-users (another user's rows are listed only to a host " &
      "administrator; anybody else gets rankings over them).")
  elif keyNamed and fleet:
    view.status = asUnknownKey
    view.caveats.add(
      "no execution under this stats key is in the fleet store. The key " &
      "may be misspelled, or shipped redacted: a key that leaves a host " &
      "under the default policy arrives as a [redacted:…] token, which " &
      "'runquota stats --fleet top' lists.")
  elif keyNamed:
    view.status = asUnknownKey
    view.caveats.add(
      "no execution under this stats key has EVER been recorded on this " &
      "host, at any scope or profile. The key may be misspelled, or the " &
      "work may never have run under a lease.")
  else:
    view.status = asNoData
    view.caveats.add(
      "capture is on and the store is reachable, and it holds no " &
      "executions at all for this query at any scope or profile.")

proc viewOfRanking*(options: StatsOptions; response: StatsResponseMessage;
                    probeRows: int): StatsAnswerView =
  result = baseView(svTop, options, response)
  var order: seq[string] = @[]
  var byKey = initTable[string, ProfileGroup]()
  for entry in response.rankings:
    let key = profileKey(entry.profile)
    if not byKey.hasKey(key):
      order.add(key)
      byKey[key] = ProfileGroup(profile: entry.profile, rankings: @[])
    byKey[key].rankings.add(entry)
  for key in order:
    result.groups.add(byKey[key])
  result.classify(response.rankings.len > 0, options.statsKey.len > 0,
    probeRows, options.fleet)
  if result.spanApplied == profileSpanWireAll and result.groups.len > 1:
    result.caveats.add(MultiProfileCaveat)
  if result.status == asOk:
    result.caveats.add(RankingSpreadCaveat)

proc viewOfExport*(options: StatsOptions; response: StatsResponseMessage;
                   probeRows: int): StatsAnswerView =
  ## The rows are taken VERBATIM. The daemon rendered them because it is
  ## the only component that knows which schema columns are integers; this
  ## one carries them and has no opinion about their contents.
  result = baseView(svExport, options, response)
  for entry in response.extensionRows:
    if entry.values.len == 1:
      result.rows.add(entry.values[0])
  result.classify(result.rows.len > 0, options.statsKey.len > 0, probeRows,
    options.fleet)
  if result.status == asOk and uint32(result.rows.len) >= options.limit and
      options.limit > 0'u32:
    result.caveats.add(ExportLimitCaveat)

# ---------------------------------------------------------------------------
# `summary`: one line per hardware profile, computed here from export rows
# ---------------------------------------------------------------------------

proc nearestRank(sorted: seq[int64]; quantile: float): int64 =
  ## Nearest-rank percentile: the smallest value with at least `quantile`
  ## of the sample at or below it. No interpolation, so every figure
  ## printed is a duration some run actually took.
  ## https://en.wikipedia.org/wiki/Percentile#The_nearest-rank_method
  let rank = max(1, int(ceil(quantile * float(sorted.len))))
  sorted[min(rank, sorted.len) - 1]

proc textField(row: JsonNode; name: string): string =
  if row.hasKey(name) and row[name].kind == JString: row[name].getStr else: ""

proc intField(row: JsonNode; name: string; present: var bool): int64 =
  present = row.hasKey(name) and row[name].kind == JInt
  if present: row[name].getBiggestInt else: 0

proc treeOutlivedRoot(row: JsonNode): bool =
  ## Whether a run whose command exited left processes of its tree running.
  ##
  ## READ FROM TWO COLUMNS, because the store has no column of its own for
  ## it. For a command that exited and ran under a lease, `degraded` has
  ## exactly one cause: its cgroup counted clearly more CPU than the command
  ## and the processes it waited for. A `degraded` row WITHOUT a lease was
  ## recorded with no daemon and says nothing about the tree.
  ## `tests/unit/t_degraded_exit_has_one_cause.nim` goes red when a second
  ## cause appears; this must then read what tells the two apart.
  ##
  ## THE EXECUTION'S OWN GRADE, never `run_capture_completeness`: that is
  ## `degraded` whenever the daemon dropped any observation of the whole run.
  ##
  ## NOT SEEN: processes left behind that used little CPU, and any on a
  ## platform or launch without a cgroup of its own. Such a run counts.
  var leased = false
  discard intField(row, "lease_id", leased)
  leased and textField(row, "capture_completeness") == "degraded"

proc durationIsTheRuns(row: JsonNode): bool =
  ## Whether the row's duration says how long the work takes: the command
  ## ended by itself, with any status, and its tree with it. A command that
  ## was signalled, timed out, was killed for memory or was cancelled was cut
  ## short.
  ##
  ## BY HOW THE RUN ENDED, never by `capture_completeness` alone: that grades
  ## the other figures, and a duration is measured the same way in all of
  ## them.
  textField(row, "termination") == "exited" and not treeOutlivedRoot(row)

proc outcomeOf(row: JsonNode): SummaryOutcome =
  var present = false
  SummaryOutcome(
    startedAtUnixMillis: intField(row, "started_at_unix_millis", present),
    gitCommit: textField(row, "run_git_commit"),
    termination: textField(row, "termination"),
    exitStatus: intField(row, "exit_status", present))

proc viewOfSummary*(options: StatsOptions; response: StatsResponseMessage;
                    probeRows: int): StatsAnswerView =
  ## THE SAME ROWS `export` RETURNS, folded per hardware profile. The
  ## daemon still does no analysis: it answers the export query, and this
  ## reads the handful of columns a summary needs out of each row. Rows
  ## arrive newest first, so the first passing and the first failing row
  ## met are the last pass and the last failure.
  result = baseView(svSummary, options, response)
  result.limit = options.limit
  var order: seq[string] = @[]
  var byProfile = initTable[string, ProfileSummary]()
  var durations = initTable[string, seq[int64]]()
  for entry in response.extensionRows:
    if entry.values.len != 1:
      continue
    var row: JsonNode
    try:
      row = parseJson(entry.values[0])
    except CatchableError:
      continue
    inc result.rowsRead
    let rowHardware = textField(row, "hardware_id")
    # Keyed by host AND hardware, as `profileKey` is (see there), unless
    # the reader asked for pooling by name (`--fleet --pool`).
    let hardwareId = if options.pool == "all": "" else: rowHardware
    let rowHost = if options.pool in ["hosts", "all"]: ""
                  else: textField(row, "host_id")
    let profileId = rowHost & "\0" & hardwareId
    if not byProfile.hasKey(profileId):
      order.add(profileId)
      var present = false
      let cores = intField(row, "logical_cores", present)
      byProfile[profileId] = ProfileSummary(
        profile: ProfileIdentityWire(
          profileIdPresent: hardwareId.len > 0, profileId: hardwareId,
          hostId: rowHost,
          cpuModel: if options.pool == "all": "" else:
            textField(row, "cpu_model"),
          logicalCores: if options.pool == "all": 0'u64 else:
            uint64(max(cores, 0))),
        ended: initOrderedTable[string, int]())
      for name in SummaryOutcomeNames:
        byProfile[profileId].ended[name] = 0
      durations[profileId] = @[]
    if options.pool.len > 0:
      let host = textField(row, "host_id")
      if host.len > 0 and host notin result.pooledHostIds:
        result.pooledHostIds.add(host)
      if rowHardware.len > 0 and rowHardware notin result.pooledHardwareIds:
        result.pooledHardwareIds.add(rowHardware)
    var summary = addr byProfile[profileId]
    inc summary.runs
    var present = false
    let termination = textField(row, "termination")
    let exitStatus = intField(row, "exit_status", present)
    let passed = termination == "exited" and present and exitStatus == 0
    let outcome =
      if passed: "ok"
      elif termination == "exited": "failed"
      else: termination
    summary.ended[outcome] = summary.ended.getOrDefault(outcome) + 1
    if textField(row, "capture_completeness") == "complete":
      inc summary.completeRuns
    if row.durationIsTheRuns():
      let millis = intField(row, "duration_millis", present)
      if present:
        inc summary.timedRuns
        durations[profileId].add(millis)
    let peak = intField(row, "peak_rss_bytes", present)
    if present and (not summary.peakPresent or peak > summary.peakRssBytes):
      summary.peakPresent = true
      summary.peakRssBytes = peak
    # A NEED THAT IS ONLY A LOWER BOUND is left out: the largest of such
    # figures would read as what the command needs.
    let covers = intField(row, "need_covers_run", present) == 1 and present
    let need = intField(row, "need_bytes", present)
    if present and covers:
      inc summary.needRuns
      summary.needBytes = max(summary.needBytes, need)
    let leafPeak = intField(row, "leaf_peak_bytes", present)
    if present:
      summary.leafPeakPresent = true
      summary.leafPeakBytes = max(summary.leafPeakBytes, leafPeak)
    if passed and not summary.lastPassPresent:
      summary.lastPassPresent = true
      summary.lastPass = outcomeOf(row)
    elif not passed and termination != "refused" and
        not summary.lastFailPresent:
      # A REFUSED ROW IS NOT A FAILURE: the command never ran. It is
      # counted under `ended` and never reported as the last failure.
      summary.lastFailPresent = true
      summary.lastFail = outcomeOf(row)
  for profileId in order:
    var summary = byProfile[profileId]
    var sorted = durations[profileId]
    sort(sorted)
    if sorted.len > 0:
      summary.durationsPresent = true
      summary.p50Millis = nearestRank(sorted, 0.5)
      summary.p90Millis = nearestRank(sorted, 0.9)
      summary.maxMillis = sorted[^1]
    result.summaries.add(summary)
  result.classify(result.rowsRead > 0, true, probeRows, options.fleet)
  if result.status == asOk:
    if result.summaries.len > 1:
      result.caveats.add(MultiProfileCaveat)
    if uint32(result.rowsRead) >= options.limit and options.limit > 0'u32:
      result.caveats.add("this summary covers only the newest " &
        $options.limit & " rows of this key; older rows are not in it. " &
        "The limit is at most " & $MaxSummaryLimit & ", and less when the " &
        "rows are too large for one answer.")
    for summary in result.summaries:
      if not summary.durationsPresent:
        result.caveats.add("profile " & summary.profile.profileId &
          " reports no durations: in every row the command was cut short, " &
          "or processes it started kept running after it.")
        break

proc unreachableView*(options: StatsOptions; detail: string): StatsAnswerView =
  ## NO DAEMON IS NOT AN EMPTY RESULT EITHER. `runquota acquire` treats a
  ## missing daemon as a non-error and runs the work standalone, which is
  ## right for work and would be very wrong here: a query that answered
  ## "nothing recorded" because nobody was listening is the failure this
  ## module exists to prevent, wearing a different hat.
  StatsAnswerView(
    verb: options.verb, statsKey: options.statsKey,
    status: asDaemonUnreachable, captureEnabled: false,
    scopeApplied: statsScopeWireOwner, spanApplied: profileSpanWireSingle,
    ownerUidPresent: false, ownerUid: 0'u64,
    diagnostic: diagnostic(diagUnavailable,
      "no runquotad answered on the default endpoint", detail),
    caveats: @[
      "runquotad is the only sanctioned reader of the observation store, " &
      "so with no daemon there is no answer to be had — not an empty one."],
    groups: @[], rows: @[], probeRowCount: 0)

proc hubUnreachableView*(options: StatsOptions; detail: string;
                         status = asHubUnreachable): StatsAnswerView =
  ## `--fleet`'s counterpart of `unreachableView`: no fleet hub answered,
  ## its answer could not be read, or (`asDenied`) it refused this reader.
  ## Never an empty result.
  result = StatsAnswerView(
    verb: options.verb, statsKey: options.statsKey, status: status,
    captureEnabled: false, scopeApplied: statsScopeWireHost,
    spanApplied: profileSpanWireAll, fleet: true,
    diagnostic: diagnostic(
      if status == asDenied: diagDenied else: diagUnavailable,
      if status == asDenied: "the fleet hub refused this reader"
      else: "no answer from the fleet hub", detail),
    caveats: @[
      if status == asDenied:
        "the fleet hub answers a reader token only; a host's token cannot " &
        "read, and a removed reader's token is refused."
      else:
        "the fleet store is read only through its hub, so with no answer " &
        "from it there is no answer to be had — not an empty one."])

# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------

proc scopeLabel(view: StatsAnswerView): string =
  result =
    case view.scopeApplied
    of statsScopeWireOwner: "scope owner-uid"
    of statsScopeWireHost: "scope host (every user)"
  if view.ownerUidPresent:
    result.add(" " & $view.ownerUid)
  result.add(
    case view.spanApplied
    of profileSpanWireSingle: ", this host profile only"
    of profileSpanWireAll: ", every hardware profile")

proc statusLines*(view: StatsAnswerView): string =
  ## The header every verb prints, and the whole of what `export` writes
  ## to stderr. Capture and status come BEFORE any number, always: a
  ## reader who scrolled past a table to find out whether to believe it
  ## would be reading the table first.
  var lines = @["runquota stats " & (if view.fleet: "--fleet " else: "") &
    $view.verb & (if view.statsKey.len > 0: " " & view.statsKey else: "")]
  lines.add("capture: " & (if view.captureEnabled: "ON" else: "OFF") &
    "   status: " & $view.status & "   " & view.scopeLabel())
  if view.diagnostic.code != diagOk:
    lines.add("diagnostic: " & $view.diagnostic.code & ": " &
      view.diagnostic.message &
      (if view.diagnostic.detail.len > 0: " (" & view.diagnostic.detail & ")"
        else: ""))
  for caveat in view.caveats:
    lines.add("! " & caveat)
  lines.join("\n")

proc isoMillis(millis: int64): string =
  fromUnix(millis div 1000).utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc shortCommit(commit: string): string =
  if commit.len == 0: "unknown commit"
  elif commit.len > 12: commit[0 ..< 12]
  else: commit

proc summaryLine*(summary: ProfileSummary; label = ""): string =
  ## ONE LINE PER PROFILE, everything an agent asks of a key on it: how
  ## many runs, how long, how much memory, how they ended, and when it last
  ## passed and last failed. `label` replaces the profile's own heading
  ## (`groupLabel`, for a fleet answer).
  var parts = @[(if label.len > 0: label else: profileLabel(summary.profile)) &
    ": n " & $summary.runs &
    " (" & $summary.completeRuns & " complete, " & $summary.timedRuns &
    " timed)"]
  parts.add(
    if summary.durationsPresent:
      "p50 " & $summary.p50Millis & "ms p90 " & $summary.p90Millis &
        "ms max " & $summary.maxMillis & "ms"
    else: "no durations")
  parts.add(
    if summary.peakPresent:
      "peak rss " & formatSize(summary.peakRssBytes, prefix = bpIEC,
        includeSpace = true)
    else: "peak rss unknown")
  # Said only where it was measured: most keys have neither figure.
  if summary.leafPeakPresent:
    parts.add("with page cache " & formatSize(summary.leafPeakBytes,
      prefix = bpIEC, includeSpace = true))
  if summary.needRuns > 0:
    parts.add("need " & formatSize(summary.needBytes, prefix = bpIEC,
      includeSpace = true) & " (n " & $summary.needRuns & ")")
  var ended: seq[string] = @[]
  for name, count in summary.ended:
    if count > 0: ended.add(name & " " & $count)
  parts.add(ended.join(", "))
  parts.add(
    if summary.lastPassPresent:
      "last pass " & isoMillis(summary.lastPass.startedAtUnixMillis) &
        " at " & shortCommit(summary.lastPass.gitCommit)
    else: "no pass")
  parts.add(
    if summary.lastFailPresent:
      "last fail " & isoMillis(summary.lastFail.startedAtUnixMillis) & " " &
        (if summary.lastFail.termination == "exited":
           "exit " & $summary.lastFail.exitStatus
         else: summary.lastFail.termination) &
        " at " & shortCommit(summary.lastFail.gitCommit)
    else: "no failure")
  parts.join(" | ")

proc outcomeJson(present: bool; outcome: SummaryOutcome): string =
  if not present: return "null"
  "{\"started_at_unix_millis\":" & $outcome.startedAtUnixMillis &
    ",\"git_commit\":" &
    (if outcome.gitCommit.len > 0: jsonEscape(outcome.gitCommit) else: "null") &
    ",\"termination\":" & jsonEscape(outcome.termination) &
    ",\"exit_status\":" & $outcome.exitStatus & "}"

proc summaryJson(summary: ProfileSummary): string =
  var ended: seq[string] = @[]
  for name, count in summary.ended:
    ended.add(jsonEscape(name) & ":" & $count)
  "{\"profile\":{\"profile_id\":" &
    (if summary.profile.profileIdPresent:
      jsonEscape(summary.profile.profileId) else: "null") &
    ",\"host_id\":" & jsonEscape(summary.profile.hostId) &
    ",\"cpu_model\":" & jsonEscape(summary.profile.cpuModel) &
    ",\"logical_cores\":" & $summary.profile.logicalCores & "}" &
    ",\"runs\":" & $summary.runs &
    ",\"complete_runs\":" & $summary.completeRuns &
    ",\"timed_runs\":" & $summary.timedRuns &
    ",\"duration_millis\":" &
    (if summary.durationsPresent:
      "{\"p50\":" & $summary.p50Millis & ",\"p90\":" & $summary.p90Millis &
        ",\"max\":" & $summary.maxMillis & "}"
    else: "null") &
    ",\"peak_rss_bytes\":" &
    (if summary.peakPresent: $summary.peakRssBytes else: "null") &
    ",\"leaf_peak_bytes\":" &
    (if summary.leafPeakPresent: $summary.leafPeakBytes else: "null") &
    ",\"need_bytes\":" &
    (if summary.needRuns > 0: $summary.needBytes else: "null") &
    ",\"need_runs\":" & $summary.needRuns &
    ",\"ended\":{" & ended.join(",") & "}" &
    ",\"last_pass\":" & outcomeJson(summary.lastPassPresent, summary.lastPass) &
    ",\"last_fail\":" & outcomeJson(summary.lastFailPresent, summary.lastFail) &
    "}"

proc renderHuman*(view: StatsAnswerView): string =
  var lines = @[statusLines(view)]
  if view.verb == svSummary:
    for summary in view.summaries:
      lines.add(summaryLine(summary, groupLabel(view, summary.profile)))
    return lines.join("\n")
  for group in view.groups:
    lines.add("")
    lines.add(groupLabel(view, group.profile))
    lines.add("  " & align("total", 12) & align("n", 8) &
      align("max", 12) & "  key")
    for entry in group.rankings:
      lines.add("  " & align($entry.totalDurationMillis & "ms", 12) &
        align($entry.sampleCount, 8) &
        align($entry.maxDurationMillis & "ms", 12) & "  " & entry.statsKey)
  lines.join("\n")

proc fleetJson(view: StatsAnswerView): string =
  ## What only a fleet answer has: the hosts' fleet names and what was
  ## pooled.
  var hosts: seq[string] = @[]
  for id, name in view.hostNames:
    hosts.add(jsonEscape(id) & ":" & jsonEscape(name))
  var pooledHosts, pooledHardware: seq[string] = @[]
  for id in view.pooledHostIds:
    pooledHosts.add(jsonEscape(id))
  for id in view.pooledHardwareIds:
    pooledHardware.add(jsonEscape(id))
  "{\"hosts\":{" & hosts.join(",") & "},\"pool\":" &
    (if view.pool.len > 0: jsonEscape(view.pool) else: "null") &
    ",\"pooled_host_ids\":[" & pooledHosts.join(",") & "]" &
    ",\"pooled_hardware_ids\":[" & pooledHardware.join(",") & "]}"

proc metadataJson(view: StatsAnswerView): string =
  var caveats: seq[string] = @[]
  for caveat in view.caveats:
    caveats.add(jsonEscape(caveat))
  "\"verb\":" & jsonEscape($view.verb) &
    ",\"stats_key\":" & jsonEscape(repairedUtf8(view.statsKey)) &
    ",\"status\":" & jsonEscape($view.status) &
    ",\"exit_code\":" & $exitCode(view.status) &
    ",\"capture_enabled\":" & (if view.captureEnabled: "true" else: "false") &
    ",\"scope_applied\":" &
    jsonEscape(case view.scopeApplied
    of statsScopeWireOwner: "owner-uid"
    of statsScopeWireHost: "host") &
    ",\"span_applied\":" &
    jsonEscape(case view.spanApplied
    of profileSpanWireSingle: "single-profile"
    of profileSpanWireAll: "all-profiles") &
    ",\"owner_uid\":" &
    (if view.ownerUidPresent: $view.ownerUid else: "null") &
    ",\"diagnostic\":{\"code\":" & jsonEscape($view.diagnostic.code) &
    ",\"message\":" & jsonEscape(view.diagnostic.message) &
    ",\"detail\":" & jsonEscape(view.diagnostic.detail) & "}" &
    ",\"widened_probe_row_count\":" & $view.probeRowCount &
    ",\"caveats\":[" & caveats.join(",") & "]" &
    (if view.fleet: ",\"fleet\":" & fleetJson(view) else: "")

proc renderJson*(view: StatsAnswerView): string =
  ## THE SAME CAVEATS, NOT JUST THE SAME NUMBERS. An agent parsing this
  ## must be able to tell capture-off from no-rows without reading prose it
  ## was never given.
  var body = ""
  case view.verb
  of svTop:
    var groups: seq[string] = @[]
    for group in view.groups:
      var rows: seq[string] = @[]
      for entry in group.rankings:
        # A key an older daemon recorded may hold bytes that are not
        # UTF-8; the JSON shows them as U+FFFD.
        rows.add("{\"stats_key\":" & jsonEscape(repairedUtf8(entry.statsKey)) &
          ",\"sample_count\":" & $entry.sampleCount &
          ",\"total_duration_millis\":" & $entry.totalDurationMillis &
          ",\"max_duration_millis\":" & $entry.maxDurationMillis & "}")
      # NESTED UNDER THE PROFILE they were measured on, so an agent that
      # wants one flat ranking has to write the pooling itself and thereby
      # own it.
      groups.add("{\"profile\":{\"profile_id\":" &
        (if group.profile.profileIdPresent:
          jsonEscape(group.profile.profileId) else: "null") &
        ",\"host_id\":" & jsonEscape(group.profile.hostId) &
        ",\"cpu_model\":" & jsonEscape(group.profile.cpuModel) &
        ",\"logical_cores\":" & $group.profile.logicalCores &
        "},\"rankings\":[" & rows.join(",") & "]}")
    body = ",\"profiles\":[" & groups.join(",") & "]"
  of svExport:
    body = ",\"rows\":[" & view.rows.join(",") & "]"
  of svSummary:
    var profiles: seq[string] = @[]
    for summary in view.summaries:
      profiles.add(summaryJson(summary))
    body = ",\"limit\":" & $view.limit & ",\"rows_read\":" & $view.rowsRead &
      ",\"profiles\":[" & profiles.join(",") & "]"
  of svCapture:
    discard
  "{" & metadataJson(view) & body & "}"

proc renderNdjson*(view: StatsAnswerView): string =
  ## STDOUT FOR `export`, and nothing but rows. A status line here would
  ## break the `jq` pipe the verb exists for; the status is on stderr and
  ## in the exit code, where it breaks nothing.
  view.rows.join("\n")

proc renderCapture*(captureEnabled: bool; detail: string;
                    asJson: bool): string =
  ## `stats capture`, rendered from the SAME `captureEnabled` bit the
  ## other verbs gate their answers on, taken from a real stats reply
  ## rather than from the inspection surface beside it. Two sources for
  ## one fact is how a command comes to say capture is on while the verb
  ## next to it returns nothing. `detail` is the daemon's `observations`
  ## object verbatim — store path, counters, retention — carried through
  ## without being re-interpreted here.
  let status = if captureEnabled: asOk else: asCaptureOff
  var caveats: seq[string] = @[]
  if not captureEnabled:
    caveats.add(CaptureOffCaveat)
  if asJson:
    var encoded: seq[string] = @[]
    for caveat in caveats:
      encoded.add(jsonEscape(caveat))
    result = "{\"verb\":\"capture\",\"status\":" & jsonEscape($status) &
      ",\"exit_code\":" & $exitCode(status) &
      ",\"capture_enabled\":" & (if captureEnabled: "true" else: "false") &
      ",\"caveats\":[" & encoded.join(",") & "]" &
      ",\"daemon_observations\":" & detail & "}"
  else:
    var lines = @["runquota stats capture",
      "capture: " & (if captureEnabled: "ON" else: "OFF") &
        "   status: " & $status]
    for caveat in caveats:
      lines.add("! " & caveat)
    lines.add("daemon detail: " & detail)
    result = lines.join("\n")
