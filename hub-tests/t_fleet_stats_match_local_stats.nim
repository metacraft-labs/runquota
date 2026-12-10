## For one host's shipped rows, every `stats --fleet` view equals the local
## `stats` view over the same rows, per host and hardware: a fleet figure
## named like a local one must mean exactly what the local one means.
##
## HOW. One observation store is filled by the store's own writers and
## exported, as a host ships it. The artifact is merged into an empty store,
## which a private `runquotad` serves: that store holds exactly the shipped
## rows, as the export redacted them. The real `runquota` CLI asks it
## `stats top`, `stats export` and `stats summary KEY`, host-wide and over
## every profile. The same artifact is ingested by a real `runquota-hubd`,
## and the same CLI asks it `stats --fleet top|export|summary`. The
## rankings, the export rows (byte for byte) and the summaries must be
## equal, and so must each answer's status. (Comparing against the host's
## own unexported store would compare redacted fleet rows with unredacted
## local ones: the promise is about the same rows.)
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * `top`: equal rankings, profiles and order. Mutations: `top` reading
##   `count()` of `key_daily` rows instead of `sum(sample_count)`; the
##   profile's CPU model left out.
## * `export`: equal rows. Mutation: `v_execution_export` without
##   `join_use_nulls` (an unmatched run's columns read `""` and `0` where the
##   local row says `null`).
## * `summary`: equal per-profile summaries. Mutation: the fleet CLI building
##   its view with anything but `viewOfSummary`.
## * A key nobody ran: both answer `unknown-key`, exit 3.
## * A reader without a token file, and a hub nobody listens on: the fleet
##   answer is `hub-unreachable`, exit 4, never an empty result.
##
## NO MOCKS: the built `runquotad`, `runquota` and `runquota-hubd`, a real
## observation store, a real ClickHouse server, real HTTP over loopback
## through the system's `curl`.

import std/[json, os, osproc, streams, strtabs, strutils, tempfiles,
  unittest]

import runquota_core/sqlite_inproc
import runquota_fleet_hub
import runquota_observation_store
import support/[artifacts, clickhouse_fixture]
import ../tests/support/private_daemon_fixture

const
  Now = 20_000'i64 * 86_400_000 + 3_600_000
  binDir = currentSourcePath().parentDir.parentDir / "build" / "bin"

suite "stats --fleet answers what stats answers locally":
  var ch: ClickHouseFixture
  var dir = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_fleet_stats_", "")
  teardown:
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  test "top, export and summary over one host's shipped rows":
    # The host's store, and the artifact it ships.
    var spec = defaultSpec("host-one")
    spec.runs = 3
    let artifacts = buildArtifacts(dir / "host", spec)
    # The shipped rows, as a store the local daemon can serve.
    let store = dir / "shipped.sqlite"
    block:
      let shipped = openObservationStore(store)
      doAssert shipped.captureEnabled, shipped.report
      for artifact in artifacts:
        let report = mergeObservationStore(shipped, artifact)
        doAssert report.outcome == moMerged, report.detail
    closePooledConnections()

    # The hub: schema, the host, a reader, the artifact.
    doAssert createFleetSchema(ch.client, "fleet") == ""
    var db = ch.client
    db.database = "fleet"
    discard db.addHost("one", "host-one", Now)
    let token = db.addReader("tester", Now)
    for artifact in artifacts:
      let host = db.loadRegistry().hosts[0]
      let r = db.ingestArtifact(host, artifact,
        createTempDir("scratch_", "", dir), Now)
      doAssert r.refusal == "", r.refusal & " " & r.detail
    writeFile(dir / "password", ch.client.password & "\n")
    let hub = startProcess(binDir / "runquota-hubd", args = @["serve",
      "--listen", "127.0.0.1:0", "--scratch", dir / "scratch",
      "--clickhouse", ch.client.endpoint, "--clickhouse-user",
      ch.client.user, "--clickhouse-password-file", dir / "password",
      "--database", "fleet"])
    defer:
      hub.terminate()
      discard hub.waitForExit()
      hub.close()
    # The hub may say other things first, on the stderr that startProcess
    # merges in: this store holds batches and no checkpoint yet, so its
    # start records a possibly-lost window and says so (`durability`).
    var ready = ""
    try:
      while not ready.startsWith("listening on "):
        ready = hub.outputStream.readLine()
    except IOError:
      discard
    require ready.startsWith("listening on ")
    let hubUrl = "http://" & ready["listening on ".len .. ^1].strip()

    # The local daemon over the same store.
    let root = dir / "daemon"
    createDir(root)
    # The daemon refuses an endpoint directory others may enter.
    setFilePermissions(root, {fpUserRead, fpUserWrite, fpUserExec})
    let socket = root / "d.sock"
    var args: seq[string] = @[]
    for arg in daemonArgs(root, socket, ["--observation-db", store,
        "--measurement", "capture=on"]):
      if arg != "--no-write-stats": args.add(arg)
    let env = privateEnv(socket)
    var daemon = launchOwned(root, socket, env, args)
    defer: stopOwned(daemon)

    # The reader's configuration.
    let config = dir / "config"
    createDir(config / "runquota")
    writeFile(config / "runquota" / "fleet-reader-token", token & "\n")
    setFilePermissions(config / "runquota" / "fleet-reader-token",
      {fpUserRead, fpUserWrite})
    let fleetEnv = newStringTable(modeCaseSensitive)
    for key, value in env: fleetEnv[key] = value
    fleetEnv["XDG_CONFIG_HOME"] = config
    fleetEnv["RUNQUOTA_FLEET_HUB"] = hubUrl

    proc stats(e: StringTableRef; words: seq[string]): (JsonNode, int) =
      let (code, output) = cli(e, @["stats"] & words)
      checkpoint words.join(" ") & " -> " & $code & ": " & output
      (parseJson(output), code)

    # The daemon verifies its store after it binds, and answers capture-off
    # until it has: wait for capture to be on before asking anything.
    var captureOn = false
    for _ in 0 ..< 600:
      let (code, output) = cli(env, @["stats", "capture", "--json"])
      if code == 0 and "\"capture_enabled\":true" in output.replace(" ", ""):
        captureOn = true
        break
      sleep(100)
    require captureOn

    let localWide = @["--all-users", "--all-profiles", "--json"]
    # top
    let (localTop, localTopCode) = stats(env, @["top"] & localWide)
    let (fleetTop, fleetTopCode) = stats(fleetEnv,
      @["--fleet", "top", "--json"])
    check localTopCode == 0
    check fleetTopCode == localTopCode
    check fleetTop["status"] == localTop["status"]
    check localTop["profiles"].len == 1
    check fleetTop["profiles"] == localTop["profiles"]
    check fleetTop["fleet"]["hosts"]["host-one"].getStr == "one"

    # export, the rows byte for byte
    let (localExport, _) = stats(env, @["export", "--limit", "600"] &
      localWide)
    let (fleetExport, fleetExportCode) = stats(fleetEnv,
      @["--fleet", "export", "--limit", "600", "--json"])
    check fleetExportCode == 0
    check localExport["rows"].len == 6
    check fleetExport["rows"] == localExport["rows"]

    # summary, of a key as shipped (the export may have redacted it)
    let key = localTop["profiles"][0]["rankings"][0]["stats_key"].getStr
    let (localSummary, _) = stats(env, @["summary", key] & localWide)
    let (fleetSummary, fleetSummaryCode) = stats(fleetEnv,
      @["--fleet", "summary", key, "--json"])
    check fleetSummaryCode == 0
    check fleetSummary["profiles"] == localSummary["profiles"]
    check fleetSummary["rows_read"] == localSummary["rows_read"]

    # A key nobody ran.
    let (localNone, localNoneCode) = stats(env, @["top", "nobody-ran-this"] &
      localWide)
    let (fleetNone, fleetNoneCode) = stats(fleetEnv,
      @["--fleet", "top", "nobody-ran-this", "--json"])
    check localNoneCode == 3
    check fleetNoneCode == 3
    check fleetNone["status"] == localNone["status"]

    # No token file, and no hub: an absent instrument, not an empty result.
    let noToken = newStringTable(modeCaseSensitive)
    for key, value in fleetEnv: noToken[key] = value
    noToken["XDG_CONFIG_HOME"] = dir / "nowhere"
    let (missing, missingCode) = stats(noToken, @["--fleet", "top", "--json"])
    check missingCode == 4
    check missing["status"].getStr == "hub-unreachable"
    let noHub = newStringTable(modeCaseSensitive)
    for key, value in fleetEnv: noHub[key] = value
    noHub["RUNQUOTA_FLEET_HUB"] = "http://127.0.0.1:1"
    let (absent, absentCode) = stats(noHub, @["--fleet", "top", "--json"])
    check absentCode == 4
    check absent["status"].getStr == "hub-unreachable"
