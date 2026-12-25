## A private ClickHouse server for one hub test: its own directory, its own
## ports on loopback, a config the test controls, stopped and removed at the
## end.
##
## NOT A MOCK: the real `clickhouse` binary the deployment runs (a newer
## release there; the `hub` dev shell provides this repository's pinned one).
## A test that cannot start it FAILS, naming what is missing: the hub tests
## have no other way to observe what ClickHouse does with a request.
##
## NO SERVER OUTLIVES ITS TEST. A test killed by the runner's timeout runs
## no teardown, so every server lives under one directory per user, named
## after the test's pid, with its own pid file, and each start first stops
## the servers of test processes that are gone (`reapOrphans`). ClickHouse's
## own watchdog is turned off, so the process a fixture holds is the server.
##
## A SERVER MAY USE 2 GiB, not the 90% of the host's memory that is
## ClickHouse's default, so the runs beside it keep theirs.
##
## The config differs from the deployment's on purpose in two more ways: the
## users, `hub` and `reader`, have passwords and loopback-only networks, and
## `system.query_log` is enabled with a short flush interval, so a test can
## check what the query log keeps.
##
## `reader` is the account Grafana reads the store with, on the tests'
## `fleet` database: `SELECT` on the `v_*` views and the two rollups and on
## nothing else, under the read profile
## (`readonly = 2`, `max_threads = 2`, `max_memory_usage = 1 GiB`,
## `max_execution_time = 30`), so a test reads the store as Grafana does.

import std/[net, os, osproc, posix, random, strtabs, strutils, times]

import runquota_fleet_hub/clickhouse

type
  ClickHouseFixture* = object
    dir*: string
    port*: int
    process*: Process
    client*: ClickHouse
    reader*: ClickHouse
      ## Grafana's user on the `fleet` database (module header).

proc freePort(): int =
  ## A port nothing listens on now; the server binds it a moment later.
  let socket = newSocket()
  defer: socket.close()
  socket.bindAddr(Port(0), "127.0.0.1")
  int(socket.getLocalAddr()[1])

proc clickhouseBinary(): string =
  result = getEnv("RUNQUOTA_CLICKHOUSE")
  if result.len == 0:
    result = findExe("clickhouse")
  if result.len == 0:
    raise newException(IOError, "no clickhouse binary: run the hub tests " &
      "inside the `hub` dev shell (`nix develop .#hub`), or set " &
      "RUNQUOTA_CLICKHOUSE")

proc zoneinfoDir(): string =
  ## ClickHouse refuses to start without a time-zone database, and NixOS has
  ## no /usr/share/zoneinfo. The `hub` dev shell sets TZDIR.
  result = getEnv("TZDIR")
  if result.len == 0 and dirExists("/usr/share/zoneinfo"):
    result = "/usr/share/zoneinfo"
  if result.len == 0 or not fileExists(result / "UTC"):
    raise newException(IOError, "no time-zone database: set TZDIR (the " &
      "`hub` dev shell does)")

proc serversRoot(): string =
  ## One directory per user, the same in every shell (a dev shell's TMPDIR
  ## is its own, so a later shell would not see an earlier one's servers).
  ## RUNQUOTA_HUB_TEST_ROOT names another, for a run that must keep all it
  ## writes in one place.
  result = getEnv("RUNQUOTA_HUB_TEST_ROOT")
  if result.len == 0:
    result = "/tmp" / ("rq-hub-tests-" & $getuid())
  doAssert result.isAbsolute, "RUNQUOTA_HUB_TEST_ROOT must be absolute"
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

proc alive(pid: int): bool =
  pid > 0 and posix.kill(Pid(pid), 0) == 0

proc reapOrphans() =
  ## Stops the server of every test process that is gone, and removes its
  ## directory.
  for kind, path in walkDir(serversRoot()):
    if kind != pcDir:
      continue
    let parts = path.extractFilename.split('-')
    if parts.len != 2:
      continue
    var owner = 0
    try: owner = parseInt(parts[0])
    except ValueError: continue
    if alive(owner):
      continue
    var server = 0
    try: server = parseInt(readFile(path / "server.pid").strip())
    except CatchableError: discard
    if alive(server):
      discard posix.kill(Pid(server), SIGTERM)
      for _ in 0 ..< 50:
        if not alive(server):
          break
        sleep(100)
      if alive(server):
        discard posix.kill(Pid(server), SIGKILL)
    try: removeDir(path)
    except OSError: discard

proc startClickHouse*(): ClickHouseFixture =
  randomize()
  reapOrphans()
  let dir = serversRoot() / ($getCurrentProcessId() & "-" & $rand(1_000_000))
  for sub in ["data", "tmp", "user_files", "format_schemas"]:
    createDir(dir / sub)
  let http = freePort()
  let tcp = freePort()
  let password = "hub-test-" & $rand(1_000_000_000)
  let readerPassword = "reader-test-" & $rand(1_000_000_000)
  writeFile(dir / "config.xml", """
<clickhouse>
  <logger><level>warning</level><log>$1/server.log</log><errorlog>$1/server.err</errorlog></logger>
  <listen_host>127.0.0.1</listen_host>
  <http_port>$2</http_port>
  <tcp_port>$3</tcp_port>
  <path>$1/data/</path>
  <tmp_path>$1/tmp/</tmp_path>
  <user_files_path>$1/user_files/</user_files_path>
  <format_schema_path>$1/format_schemas/</format_schema_path>
  <timezone>UTC</timezone>
  <mark_cache_size>67108864</mark_cache_size>
  <max_server_memory_usage>2147483648</max_server_memory_usage>
  <query_log>
    <database>system</database>
    <table>query_log</table>
    <flush_interval_milliseconds>500</flush_interval_milliseconds>
  </query_log>
  <users_config>$1/users.xml</users_config>
</clickhouse>
""" % [dir, $http, $tcp])
  writeFile(dir / "users.xml", """
<clickhouse>
  <profiles>
    <default><log_queries>1</log_queries></default>
    <reader>
      <readonly>2</readonly>
      <max_threads>2</max_threads>
      <max_memory_usage>1073741824</max_memory_usage>
      <max_execution_time>30</max_execution_time>
    </reader>
  </profiles>
  <quotas><default/></quotas>
  <users>
    <hub>
      <password>$1</password>
      <networks><ip>127.0.0.1</ip></networks>
      <profile>default</profile>
      <quota>default</quota>
    </hub>
    <reader>
      <password>$2</password>
      <networks><ip>127.0.0.1</ip></networks>
      <profile>reader</profile>
      <quota>default</quota>
      <grants>
        <query>GRANT SELECT ON fleet.v_*</query>
        <query>GRANT SELECT ON fleet.key_daily</query>
        <query>GRANT SELECT ON fleet.ambient_hourly</query>
      </grants>
    </reader>
  </users>
</clickhouse>
""" % [password, readerPassword])
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["TZ"] = "UTC"
  env["TZDIR"] = zoneinfoDir()
  env["CLICKHOUSE_WATCHDOG_ENABLE"] = "0"
  let process = startProcess(clickhouseBinary(),
    args = ["server", "--config-file=" & dir / "config.xml",
      "--pid-file=" & dir / "server.pid"],
    workingDir = dir, env = env, options = {poStdErrToStdOut})
  result = ClickHouseFixture(dir: dir, port: http, process: process,
    client: ClickHouse(endpoint: "http://127.0.0.1:" & $http, user: "hub",
      password: password),
    reader: ClickHouse(endpoint: "http://127.0.0.1:" & $http, user: "reader",
      password: readerPassword, database: "fleet"))
  let deadline = epochTime() + 60.0
  while epochTime() < deadline:
    if not process.running:
      let log = (try: readFile(dir / "server.err") except IOError: "")
      raise newException(IOError, "clickhouse server exited at start: " &
        log[max(0, log.len - 2000) .. ^1])
    try:
      if result.client.execute("SELECT 1").strip() == "1":
        return
    except ClickHouseError:
      discard
    sleep(200)
  process.terminate()
  raise newException(IOError, "clickhouse server did not answer within 60 s")

proc stop*(f: var ClickHouseFixture) =
  if f.process != nil:
    f.process.terminate()
    discard f.process.waitForExit(20_000)
    f.process.close()
    f.process = nil
  try: removeDir(f.dir)
  except OSError: discard
