## A private ClickHouse server for one hub test: its own directory, its own
## ports on loopback, a config the test controls, stopped and removed at the
## end.
##
## NOT A MOCK: the real `clickhouse` binary the deployment runs (a newer
## release there; the `hub` dev shell provides this repository's pinned one).
## A test that cannot start it FAILS, naming what is missing: the hub tests
## have no other way to observe what ClickHouse does with a request.
##
## The config differs from the deployment's on purpose in two ways: one user,
## `hub`, with a password and loopback-only networks, and `system.query_log`
## enabled with a short flush interval, so a test can check what the query
## log keeps.

import std/[net, os, osproc, random, strtabs, strutils, times]

import runquota_fleet_hub/clickhouse

type
  ClickHouseFixture* = object
    dir*: string
    port*: int
    process*: Process
    client*: ClickHouse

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

proc startClickHouse*(): ClickHouseFixture =
  randomize()
  let dir = getTempDir() / ("rq-hub-ch-" & $getCurrentProcessId() & "-" &
    $rand(1_000_000))
  for sub in ["data", "tmp", "user_files", "format_schemas"]:
    createDir(dir / sub)
  let http = freePort()
  let tcp = freePort()
  let password = "hub-test-" & $rand(1_000_000_000)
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
  <profiles><default><log_queries>1</log_queries></default></profiles>
  <quotas><default/></quotas>
  <users>
    <hub>
      <password>$1</password>
      <networks><ip>127.0.0.1</ip></networks>
      <profile>default</profile>
      <quota>default</quota>
    </hub>
  </users>
</clickhouse>
""" % [password])
  var env = newStringTable()
  for k, v in envPairs():
    env[k] = v
  env["TZ"] = "UTC"
  env["TZDIR"] = zoneinfoDir()
  let process = startProcess(clickhouseBinary(),
    args = ["server", "--config-file=" & dir / "config.xml"],
    workingDir = dir, env = env, options = {poStdErrToStdOut})
  result = ClickHouseFixture(dir: dir, port: http, process: process,
    client: ClickHouse(endpoint: "http://127.0.0.1:" & $http, user: "hub",
      password: password))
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
