## Benchmark records through a real daemon (docs/database.md, "Benchmark
## records"): `runquota bench record`, and the daemon's checks of a CI
## job's OIDC token.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * `runquota bench record` reads the interchange file, declares the suite
##   in the repository GitHub Actions names, and the daemon writes one
##   record stamped with its host, its hardware, the caller and the time,
##   with one result per entry, journaled for shipping. Mutation: the
##   daemon not stamping the hardware (the record is refused by the store).
## * A file whose entries name no direction, with no `--direction`, is
##   refused as a usage error naming them, and nothing is recorded.
## * A token is accepted from a service account when it names this host's
##   attest audience, has not expired and was not used; then refused when
##   used again, expired, addressed to another host, or sent by a caller
##   the host does not list as a service account, which may still record
##   without one. Mutations: the expiry check dropped; the audience check
##   dropped; the service-account check dropped.
##
## The token is built here and not signed: the daemon reads its claims and
## never verifies a signature, which is the fleet hub's work
## (`t_hub_benchmark_attestation`).
##
## NO MOCKS: the real `runquotad` and `runquota` binaries over a real
## socket, the real client library, the store read back. The daemon's CPU
## pressure input is pinned, as in every daemon test.

when defined(linux) or defined(macosx):
  import std/[json, os, osproc, posix, strtabs, strutils, times, unittest]

  import runquota_client
  import runquota_core
  import runquota_core/jwt
  import runquota_protocol
  import daemon_binary
  import pinned_cpu_pressure
  import private_daemon_fixture

  const GiB = 1024'u64 * 1024 * 1024
  const Remote = "github.com/o/bench-repo"

  proc hostFile(root: string; shareOwner = $getuid()) =
    writeFile(root / "host.toml", "schema = \"runquota.host-config.v1\"\n" &
      "\n[fleet]\nhub = \"https://hub.example.invalid\"\n" &
      "hub-ca-file = \"/etc/runquota/fleet-hub-ca.pem\"\n" &
      "share-owners = [\"" & shareOwner & "\"]\n")

  proc startDaemon(root, socket: string): Process =
    var args = @["--socket", socket,
      "--host-config", root / "host.toml",
      "--host-identity-file", root / "host-id",
      "--observation-db", root / "observations.sqlite3",
      "--estimate-db", root / "est.sqlite",
      "--cpu-milli", "16000",
      "--memory-bytes", $(16'u64 * GiB),
      "--memory-pressure-source", "unavailable",
      "--ambient-sample-interval-millis", "0",
      "--measurement", "capture=on"]
    args.add(pinnedCpuPressureArgs(root))
    startProcess(daemonPath(), env = privateEnv(socket), args = args,
      options = {poStdErrToStdOut})

  proc awaitCapture(socket: string): bool =
    for _ in 0 ..< 600:
      let (code, text) = cli(privateEnv(socket), ["observations", "--json"])
      if code == 0 and "\"capture_enabled\":true" in text:
        return true
      sleep(50)

  proc sqliteScalar(db, sql: string): string =
    let (text, code) = execCmdEx(quoteShell(findExe("sqlite3")) & " " &
      quoteShell(db) & " " & quoteShell(sql))
    if code != 0: "error: " & text else: text.strip()

  proc token(audience: string; expiresAt: int64; jti: string): string =
    base64UrlEncode($(%*{"alg": "RS256", "kid": "test"})) & "." &
      base64UrlEncode($(%*{"aud": audience, "exp": expiresAt, "jti": jti,
        "iss": "https://token.actions.githubusercontent.com"})) & "." &
      base64UrlEncode("unsigned")

  proc entry(metric: string): BenchmarkResultWire =
    BenchmarkResultWire(metric: metric, unit: "ms", value: 2.5,
      samples: 5, shape: "unimodal")

  proc hostIdOf(): string =
    var client = connectDefault()
    defer: client.close()
    parseJson(client.inspectionJson("status")){"host_id"}.getStr

  proc record(jwt: string): (bool, string) =
    ## Through the client: (written, the daemon's refusal).
    var client = connectDefault()
    defer: client.close()
    var session = client.registerSession("rq-bench", "1")
    defer: session.closeSession()
    let task = session.declareTask(Remote, "bench", "throughput")
    if task.len == 0:
      return (false, "the task was not declared")
    try:
      let recorded = session.recordBenchmark(RecordBenchmarkMessage(
        taskId: task, gitCommit: "abc", oidcJwt: jwt,
        results: @[entry("wall")]))
      (recorded.attestable == (jwt.len > 0), "")
    except RunQuotaClientError as e:
      (false, e.msg)

  suite "benchmark records through the daemon":
    test "runquota bench record writes a stamped, journaled record":
      let root = scratchDir("rqbench")
      let socket = root / "ep" / "d.sock"
      let db = root / "observations.sqlite3"
      hostFile(root)
      var daemon: Process = nil
      try:
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        prerequisite awaitCapture(socket), "capture never came on"
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")
        let results = root / "results.json"
        writeFile(results, $(%*[
          {"name": "wall", "unit": "ms", "value": 12.5, "samples": 10,
           "shape": "unimodal"},
          {"name": "ops", "unit": "1/s", "value": 900, "samples": 10,
           "shape": "unimodal", "direction": "bigger",
           "extra": "alert-threshold=110%"}]))
        var env = privateEnv(socket)
        env["GITHUB_REPOSITORY"] = "o/bench-repo"
        env["GITHUB_SERVER_URL"] = "https://github.com"
        env["GITHUB_SHA"] = "abc123"
        env["GITHUB_REF"] = "refs/heads/dev"
        # Neither a direction per entry nor --direction: refused whole.
        let (refusedCode, refusedText) = cli(env, ["bench", "record",
          "--suite", "throughput", results])
        checkpoint refusedText
        check refusedCode == 2
        check "no direction for wall" in refusedText
        check sqliteScalar(db, "select count(*) from benchmark_records;") ==
          "0"
        let (code, text) = cli(env, ["bench", "record", "--suite",
          "throughput", "--direction", "smaller", results])
        checkpoint text
        check code == 0
        check "unattested" in text
        let hostId = hostIdOf()
        check sqliteScalar(db, "select host_id || '|' || owner_uid || '|' || " &
          "git_commit || '|' || git_ref || '|' || mode from " &
          "benchmark_records;") == hostId & "|" & $getuid() &
          "|abc123|refs/heads/dev|measure"
        check sqliteScalar(db, "select count(*) from benchmark_records r " &
          "join hardware_identities h on h.hardware_id = r.hardware_id;") ==
          "1"
        check sqliteScalar(db, "select group_concat(metric || ':' || " &
          "direction, ',') from (select * from benchmark_results order by " &
          "metric);") == "ops:bigger,wall:smaller"
        check sqliteScalar(db, "select t.kind || '/' || t.name || '@' || " &
          "r.canonical_remote from benchmark_records b join tasks t on " &
          "t.task_id = b.task_id join repositories r on r.repository_id = " &
          "t.repository_id;") == "bench/throughput@" & Remote
        check sqliteScalar(db, "select count(*) from ship_journal where " &
          "table_name = 'benchmark_records';") == "1"
      finally:
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard

    test "a token: this host's, live, once, from a service account":
      let root = scratchDir("rqbenchtok")
      let socket = root / "ep" / "d.sock"
      let db = root / "observations.sqlite3"
      hostFile(root)
      var daemon: Process = nil
      try:
        daemon = startDaemon(root, socket)
        prerequisite awaitSocket(daemon, socket),
          daemon.startupContext("the daemon did not bind " & socket)
        prerequisite awaitCapture(socket), "capture never came on"
        putEnv("RUNQUOTA_SOCKET", socket)
        putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
        putEnv("RUNQUOTA_MEMORY_CAP", "none")
        let hostId = hostIdOf()
        require hostId.len > 0
        let live = getTime().toUnix + 300
        let accepted = record(token(attestAudience(hostId), live, "j-1"))
        checkpoint accepted[1]
        check accepted[0]
        check sqliteScalar(db, "select oidc_jti from benchmark_records;") ==
          "j-1"
        let reused = record(token(attestAudience(hostId), live, "j-1"))
        check not reused[0]
        check "already used" in reused[1]
        let expired = record(token(attestAudience(hostId),
          getTime().toUnix - 5, "j-2"))
        check not expired[0]
        check "expired" in expired[1]
        let elsewhere = record(token(attestAudience("another-host"), live,
          "j-3"))
        check not elsewhere[0]
        check "audience" in elsewhere[1]
        check sqliteScalar(db, "select count(*) from benchmark_records;") ==
          "1"
        # The host stops listing the caller as a service account.
        hostFile(root, shareOwner = "ci-nobody-*")
        check cli(privateEnv(socket), ["config", "reload"])[0] == 0
        let person = record(token(attestAudience(hostId), live, "j-4"))
        check not person[0]
        check "service account" in person[1]
        let plain = record("")
        checkpoint plain[1]
        check plain[0]
        check sqliteScalar(db, "select count(*) from benchmark_records;") ==
          "2"
      finally:
        if daemon != nil: stopOwned(daemon)
        try: removeDir(root)
        except CatchableError: discard

else:
  import ../support/reasoned_skip
  platformUnavailable("t_bench_record_through_the_daemon", "Linux and macOS",
    "the daemon fixture is POSIX")
