## `runquota fleet ship`, end to end: a real daemon's journal shipped to a
## real `runquota-hubd` (docs/database.md, "Shipping to the fleet store").
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * RETRIES AND ACKS. Against a hub that refuses (the host is not
##   registered yet, 401) the shipper exits 1, deletes the batch's
##   artifacts, keeps the cursor, and records the failure and the next
##   attempt: 5 minutes after the first failure, 10 after the second. A run
##   without `--now` before that attempt is due does nothing. Once the hub
##   accepts, the whole batch is sent again, acknowledged, and the cursor
##   reaches the last export; the failure state clears and the rows are in
##   the fleet store. Mutations: the cursor acknowledged on a refusal; the
##   backoff not doubling; the artifacts left in the spool.
## * DEFERS WHILE LEASED. With `[fleet] defer-while-leased` and a lease
##   held, the shipper exits 0 and the hub receives nothing; with the
##   deferral a day old it ships anyway, the forced export is counted, and
##   the acknowledgement clears the deferral. Mutations: the shipper
##   treating the deferral as a failure (it exits 1 and records it).
## * THE PINNED AUTHORITY. An https hub without `hub-ca-file` is refused
##   and recorded before anything is exported; a hub whose certificate
##   another authority issued is not reached (curl's certificate error)
##   and nothing is ingested, while through the pinned authority the
##   artifact is ingested. The hub sits behind a TLS terminator (socat), as
##   a deployment puts it. Mutations: `--cacert` not passed (the
##   right authority fails too).
##
## NO MOCKS: the built `runquotad`, `runquota` and `runquota-hubd`, a real
## observation store, a real ClickHouse server, real HTTP over loopback
## through the system's `curl`, certificates `openssl` makes and a `socat`
## TLS terminator.

import std/[json, net, os, osproc, posix, streams, strtabs, strutils,
  tempfiles, times, unittest]

import runquota_client
import runquota_core
import runquota_core/sqlite_inproc
import runquota_fleet_hub
import runquota_observation_store
import runquota_protocol
import support/clickhouse_fixture
import ../tests/support/private_daemon_fixture

const
  binDir = currentSourcePath().parentDir.parentDir / "build" / "bin"
  GiB = 1024'u64 * 1024 * 1024

proc nowMillis(): int64 = (epochTime() * 1000).int64

proc hostRoot(dir: string): string =
  ## The daemon's directory, which is also its endpoint directory: the
  ## daemon refuses one others may enter.
  result = dir / "host"
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc writeHostFile(root, hub: string; extra = "") =
  writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n\n" &
    "[fleet]\nhub = \"" & hub & "\"\ntoken-file = \"" & root / "token" &
    "\"\nshare-owners = [\"" & $getuid() & "\"]\n" & extra)

proc writeToken(root, token: string) =
  writeFile(root / "token", token & "\n")
  setFilePermissions(root / "token", {fpUserRead, fpUserWrite})

proc fleet(env: StringTableRef): JsonNode =
  let (code, text) = cli(env, ["fleet", "status", "--json"])
  checkpoint "fleet status: " & text
  if code != 0: newJNull() else: parseJson(text)

proc ship(env: StringTableRef; args: openArray[string] = ["--now"]):
    (int, string) =
  let (code, text) = cli(env, @["fleet", "ship"] & @args)
  checkpoint "fleet ship " & args.join(" ") & " -> " & $code & ": " & text
  (code, text)

proc startDaemon(root, socket: string; env: StringTableRef): Process =
  var args: seq[string] = @[]
  for arg in daemonArgs(root, socket, ["--observation-db",
      root / "obs.sqlite", "--measurement", "capture=on",
      "--cpu-milli", "16000", "--memory-bytes", $(16'u64 * GiB)]):
    if arg != "--no-write-stats": args.add(arg)
  launchOwned(root, socket, env, args)

proc awaitJournalOn(env: StringTableRef): bool =
  for _ in 0 ..< 600:
    let f = fleet(env)
    if f.kind == JObject and f{"journal_on"}.getBool:
      return true
    sleep(50)

proc awaitPending(env: StringTableRef): bool =
  ## Until the daemon has journaled a finished lease's rows: it writes them
  ## on a drain thread, after the lease ends. A ship before that finds
  ## nothing pending, and nothing pending is never deferred.
  for _ in 0 ..< 600:
    let f = fleet(env)
    if f.kind == JObject and f{"store"}{"backlog"}.getBiggestInt(0) > 0:
      return true
    sleep(50)

proc finishOne(key: string) =
  var client = connectDefault()
  defer: client.close()
  var session = client.registerSession("rq-ship", "1")
  var request = resourceRequest(key, milliCpu(100),
    bytes(1024'u64 * 1024'u64))
  request.commandStatsId = key
  var lease = session.requestLease(request)
  doAssert lease.active
  lease.markStarting()
  lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
  lease.finish(succeeded())
  session.closeSession()

proc hostIdOf(env: StringTableRef): string =
  let (code, text) = cli(env, ["status", "--json"])
  doAssert code == 0, text
  parseJson(text){"host_id"}.getStr

proc spoolFiles(root: string): seq[string] =
  if dirExists(root / "fleet-spool"):
    for kind, path in walkDir(root / "fleet-spool"):
      if kind == pcFile: result.add(path)

suite "runquota fleet ship":
  var ch: ClickHouseFixture
  var dir = ""
  var hub: Process = nil
  var hubUrl = ""
  setup:
    ch = startClickHouse()
    dir = createTempDir("rq_fleet_ship_", "")
    doAssert createFleetSchema(ch.client, "fleet") == ""
    writeFile(dir / "password", ch.client.password & "\n")
    hub = startProcess(binDir / "runquota-hubd", args = @["serve",
      "--listen", "127.0.0.1:0", "--scratch", dir / "scratch",
      "--clickhouse", ch.client.endpoint, "--clickhouse-user",
      ch.client.user, "--clickhouse-password-file", dir / "password",
      "--database", "fleet"])
    # The hub may say other things first (a durability window) on the
    # stderr startProcess merges in.
    var ready = ""
    try:
      while not ready.startsWith("listening on "):
        ready = hub.outputStream.readLine()
    except IOError:
      discard
    doAssert ready.startsWith("listening on "), ready
    hubUrl = "http://" & ready["listening on ".len .. ^1].strip()
  teardown:
    if hub != nil:
      hub.terminate()
      discard hub.waitForExit()
      hub.close()
    closePooledConnections()
    removeDir(dir)
    ch.stop()

  proc hubCli(args: openArray[string]): (int, string) =
    let p = startProcess(binDir / "runquota-hubd", args = @args & @[
      "--clickhouse", ch.client.endpoint, "--clickhouse-user",
      ch.client.user, "--clickhouse-password-file", dir / "password",
      "--database", "fleet"], options = {poStdErrToStdOut})
    let output = p.outputStream.readAll()
    result = (p.waitForExit(), output)
    p.close()

  proc hubExecutions(hostId: string): int =
    var db = ch.client
    db.database = "fleet"
    parseInt(db.execute("SELECT count() FROM executions FINAL WHERE " &
      "host_id = {h:String} FORMAT TSV", [("param_h",
      stringParam(hostId))]).strip())

  test "a refusal backs off and keeps the cursor; acceptance acknowledges":
    let root = hostRoot(dir)
    let socket = root / "d.sock"
    writeHostFile(root, hubUrl)
    writeToken(root, "rqfh_not-a-registered-token")
    let env = privateEnv(socket)
    var daemon = startDaemon(root, socket, env)
    defer: stopOwned(daemon)
    putEnv("RUNQUOTA_SOCKET", socket)
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    require awaitJournalOn(env)
    finishOne("fleet-ship-one")
    require awaitPending(env)
    let hostId = hostIdOf(env)
    require hostId.len > 0

    # Refused: exit 1, nothing acknowledged, the failure recorded with the
    # next attempt five minutes out, and the batch's artifacts deleted.
    let before = nowMillis()
    let (refused, refusedText) = ship(env)
    check refused == 1
    check "HTTP 401" in refusedText
    var state = fleet(env){"store"}
    check state{"acked_seq"}.getBiggestInt == 0
    check state{"last_exported_seq"}.getBiggestInt > 0
    check state{"consecutive_failures"}.getInt == 1
    check "HTTP 401" in state{"last_error"}.getStr
    let firstNext = state{"next_attempt_at_unix_millis"}.getBiggestInt
    check firstNext >= before + 5 * 60_000
    check firstNext <= nowMillis() + 5 * 60_000
    check spoolFiles(root).len == 0
    # Refused again: the wait doubles.
    let again = nowMillis()
    check ship(env)[0] == 1
    state = fleet(env){"store"}
    check state{"consecutive_failures"}.getInt == 2
    let secondNext = state{"next_attempt_at_unix_millis"}.getBiggestInt
    check secondNext >= again + 10 * 60_000
    check secondNext <= nowMillis() + 10 * 60_000
    # Not due yet, and no --now: nothing is attempted.
    let (early, earlyText) = ship(env, [])
    check early == 0
    check "not due" in earlyText
    check fleet(env){"store"}{"consecutive_failures"}.getInt == 2

    # The hub learns the host: the whole batch goes again and is
    # acknowledged.
    let (added, token) = hubCli(["hosts", "add", "one", "--host-id", hostId])
    require added == 0
    writeToken(root, token.strip())
    let (accepted, acceptedText) = ship(env)
    check accepted == 0
    check "shipped" in acceptedText
    state = fleet(env){"store"}
    check state{"acked_seq"}.getBiggestInt ==
      state{"last_exported_seq"}.getBiggestInt
    check state{"acked_seq"}.getBiggestInt > 0
    check state{"consecutive_failures"}.getInt == 0
    check state{"next_attempt_at_unix_millis"}.kind == JNull
    check state{"last_error"}.kind == JNull
    check hubExecutions(hostId) == 1
    check spoolFiles(root).len == 0

  test "a held lease defers; a day of deferral ships anyway, counted":
    let root = hostRoot(dir)
    let socket = root / "d.sock"
    writeHostFile(root, hubUrl, "defer-while-leased = true\n")
    let env = privateEnv(socket)
    var daemon = startDaemon(root, socket, env)
    defer: stopOwned(daemon)
    putEnv("RUNQUOTA_SOCKET", socket)
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    require awaitJournalOn(env)
    let hostId = hostIdOf(env)
    let (added, token) = hubCli(["hosts", "add", "one", "--host-id", hostId])
    require added == 0
    writeToken(root, token.strip())
    finishOne("fleet-ship-deferred")
    require awaitPending(env)

    var holder = connectDefault()
    defer: holder.close()
    var session = holder.registerSession("rq-ship-hold", "1")
    var lease = session.requestLease(resourceRequest("fleet-hold",
      milliCpu(100), bytes(1024'u64 * 1024'u64)))
    require lease.active
    # Deferred: not a failure, nothing sent.
    let (deferred, deferredText) = ship(env)
    check deferred == 0
    check "deferred" in deferredText
    var state = fleet(env){"store"}
    check state{"deferring_since_unix_millis"}.kind == JInt
    check state{"consecutive_failures"}.getInt == 0
    check hubExecutions(hostId) == 0
    # A day of deferral: shipped anyway, and counted.
    check runSqlite(root / "obs.sqlite", "update fleet_shipping set " &
      "deferring_since_unix_millis = " & $(nowMillis() - 86_400_000 - 1000) &
      " where id = 1;").ok
    let (forced, forcedText) = ship(env)
    check forced == 0
    check "shipped" in forcedText
    state = fleet(env){"store"}
    check state{"forced_after_deferral"}.getInt == 1
    check state{"deferring_since_unix_millis"}.kind == JNull
    check hubExecutions(hostId) == 1
    lease.markStarting()
    lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
    lease.finish(succeeded())
    session.closeSession()

  test "the hub is trusted through the pinned authority only":
    let root = hostRoot(dir)
    let socket = root / "d.sock"
    # https without hub-ca-file: refused before anything is exported.
    writeHostFile(root, "https://127.0.0.1:1")
    writeToken(root, "rqfh_unused")
    let env = privateEnv(socket)
    var daemon = startDaemon(root, socket, env)
    defer: stopOwned(daemon)
    putEnv("RUNQUOTA_SOCKET", socket)
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    putEnv("RUNQUOTA_MEMORY_CAP", "none")
    require awaitJournalOn(env)
    let (unpinned, unpinnedText) = ship(env)
    check unpinned == 1
    check "hub-ca-file" in unpinnedText
    var state = fleet(env){"store"}
    check "hub-ca-file" in state{"last_error"}.getStr
    check state{"last_exported_seq"}.getBiggestInt == 0

    # Two authorities; the hub's certificate is the first's.
    proc openssl(args: openArray[string]) =
      let (text, code) = execCmdEx("openssl " & args.join(" "))
      doAssert code == 0, text
    let pki = dir / "pki"
    createDir(pki)
    for ca in ["right", "wrong"]:
      openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=" & ca & "-ca", "-keyout", pki / (ca & "-ca.key"),
        "-out", pki / (ca & "-ca.pem")])
    openssl(["req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=127.0.0.1",
      "-addext", "subjectAltName=IP:127.0.0.1", "-keyout", pki / "hub.key",
      "-out", pki / "hub.csr"])
    writeFile(pki / "ext.cnf", "subjectAltName=IP:127.0.0.1\n")
    openssl(["x509", "-req", "-in", pki / "hub.csr", "-CA",
      pki / "right-ca.pem", "-CAkey", pki / "right-ca.key",
      "-CAcreateserial", "-days", "1", "-extfile", pki / "ext.cnf",
      "-out", pki / "hub.pem"])
    # The hub behind a TLS terminator with that certificate, as a deployment
    # puts it behind one: only the pinned authority gets through, and then
    # the artifact really is ingested.
    let probe = newSocket()
    probe.bindAddr(Port(0), "127.0.0.1")
    let port = probe.getLocalAddr()[1].int
    probe.close()
    let hubAddress = hubUrl["http://".len .. ^1]
    let tls = startProcess("socat", args = ["OPENSSL-LISTEN:" & $port &
      ",bind=127.0.0.1,reuseaddr,fork,verify=0,cert=" & pki / "hub.pem" &
      ",key=" & pki / "hub.key", "TCP:" & hubAddress],
      options = {poUsePath, poStdErrToStdOut})
    defer:
      tls.terminate()
      discard tls.waitForExit()
      tls.close()
    sleep(500)
    let hostId = hostIdOf(env)
    let (added, token) = hubCli(["hosts", "add", "one", "--host-id", hostId])
    require added == 0
    writeToken(root, token.strip())
    finishOne("fleet-ship-tls")
    require awaitPending(env)
    # THE HUB'S REAL AUTHORITY IN EVERY DEFAULT TRUST LOCATION, so only the
    # pin can refuse it: the bundle and directory curl and OpenSSL read when
    # nothing overrides them (`CURL_CA_BUNDLE`, `SSL_CERT_FILE`, a hashed
    # `SSL_CERT_DIR`). A shipper that pinned only half (no `--capath`, or a
    # curl that also consults its default store) reaches the hub here with
    # the wrong pin. https://curl.se/docs/sslcerts.html
    let trusted = pki / "default-trust"
    createDir(trusted)
    copyFile(pki / "right-ca.pem", trusted / "right-ca.pem")
    openssl(["rehash", trusted])
    let trustingEnv = newStringTable(modeCaseSensitive)
    for key, value in env.pairs:
      trustingEnv[key] = value
    trustingEnv["CURL_CA_BUNDLE"] = pki / "right-ca.pem"
    trustingEnv["SSL_CERT_FILE"] = pki / "right-ca.pem"
    trustingEnv["SSL_CERT_DIR"] = trusted
    for (ca, reaches) in [("wrong", false), ("right", true)]:
      checkpoint ca
      writeHostFile(root, "https://127.0.0.1:" & $port,
        "hub-ca-file = \"" & pki / (ca & "-ca.pem") & "\"\n")
      check cli(env, ["config", "reload"])[0] == 0
      let (code, text) = ship(trustingEnv)
      if reaches:
        check code == 0
        check "shipped" in text
        check hubExecutions(hostId) == 1
      else:
        check code == 1
        check "the hub was not reached" in text
        check "certificate" in text.toLowerAscii
        check hubExecutions(hostId) == 0
