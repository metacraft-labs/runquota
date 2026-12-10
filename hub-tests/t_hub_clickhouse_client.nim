## The fleet hub's ClickHouse client keeps every shipped value out of SQL
## text (RowBinary rows, typed parameters), against a real server.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * RowBinary round-trips every byte string and NULL, and every integer and
##   real exactly. Mutation: a wrong varint or byte order (the values read
##   back differ, or the insert is refused).
## * A typed parameter is a value, never SQL: keys holding quotes,
##   backslashes, tabs and newlines match exactly themselves, and a classic
##   injection string matches nothing. Mutation: the parameter escaping
##   dropped (a quote ends the literal and the request fails or matches
##   wrongly).
## * Nothing a host shipped reaches `system.query_log`: after rows and keys
##   holding a unique secret are inserted (RowBinary) and looked up (an
##   external table), the log holds no query whose text contains it.
##   POSITIVE CONTROL: a query that does put a literal in its text is found
##   there, so the log is on and searched. Mutation: the lookup's keys sent
##   as a typed parameter instead.
## * WHY THE KEYS GO AS AN EXTERNAL TABLE: a typed parameter's value IS
##   logged, substituted into the query text. Pinned here as a fact about
##   ClickHouse, so a version that changes it is noticed.
## * An external-table lookup returns exactly the keys it holds, hostile
##   bytes included.
## * A table or column name that is not a plain identifier is refused
##   before anything is sent.
##
## NO MOCKS: a real `clickhouse server` (hub-tests/support/clickhouse_fixture).

import std/[algorithm, json, options, strutils, unittest]

import runquota_fleet_hub
import support/clickhouse_fixture

const
  Secret = "fleet-secret-7c1f0e"
  ControlMarker = "query-log-control-4d2a91"
    ## Shares nothing with `Secret`, so the control's own log rows can never
    ## be counted as a shipped value reaching the log.
  Hostile = @["it's", "back\\slash", "tab\tand\nnewline", "unicode: é",
    "x' OR '1'='1"]

proc row(w: var RowBinaryWriter; host, key: string; value: int64;
         note: Option[string]; ratio: float64) =
  w.putString(host)
  w.putString(key)
  w.putInt64(value)
  w.putNullableString(note)
  w.putFloat64(ratio)

suite "the hub's ClickHouse client":
  var ch: ClickHouseFixture
  setup:
    ch = startClickHouse()
    discard ch.client.execute("CREATE TABLE probe (host_id String, " &
      "k String, v Int64, note Nullable(String), ratio Float64) " &
      "ENGINE = MergeTree ORDER BY (host_id, k)")
  teardown:
    ch.stop()

  test "RowBinary round-trips strings, NULL, integers and reals":
    var w: RowBinaryWriter
    for i, key in Hostile:
      w.row("h1", key, int64(i) - 3_000_000_000'i64, some(key & Secret),
        0.25 * float64(i))
    w.row("h1", "null-note", high(int64), none(string), -1.5)
    ch.client.insertRowBinary("probe", ["host_id", "k", "v", "note",
      "ratio"], w.buf)
    let answer = ch.client.execute("SELECT k, v, note, ratio FROM probe " &
      "ORDER BY k FORMAT JSONEachRow SETTINGS " &
      "output_format_json_quote_64bit_integers = 0")
    var seen = 0
    for line in answer.strip().splitLines():
      let j = parseJson(line)
      let k = j["k"].getStr
      if k == "null-note":
        check j["note"].kind == JNull
        check j["v"].getBiggestInt == high(int64)
        check j["ratio"].getFloat == -1.5
      else:
        let i = Hostile.find(k)
        check i >= 0
        check j["v"].getBiggestInt == int64(i) - 3_000_000_000'i64
        check j["note"].getStr == k & Secret
        check j["ratio"].getFloat == 0.25 * float64(i)
      inc seen
    check seen == Hostile.len + 1

  test "a typed parameter is a value, never SQL":
    var w: RowBinaryWriter
    for key in Hostile:
      w.row("h1", key, 1, none(string), 0.0)
    ch.client.insertRowBinary("probe", ["host_id", "k", "v", "note",
      "ratio"], w.buf)
    let query = "SELECT k FROM probe WHERE host_id = {h:String} AND " &
      "k IN {keys:Array(String)} ORDER BY k FORMAT JSONEachRow"
    for key in Hostile:
      let answer = ch.client.execute(query, [
        ("param_h", stringParam("h1")),
        ("param_keys", stringArrayParam([key, "absent"]))])
      let lines = answer.strip().splitLines()
      check lines.len == 1
      if lines.len == 1:
        check parseJson(lines[0])["k"].getStr == key
    # The classic injection, as the host id: it matches no row.
    let injected = ch.client.execute("SELECT count() FROM probe WHERE " &
      "host_id = {h:String}", [("param_h", stringParam("h1' OR '1'='1"))])
    check injected.strip() == "0"

  test "nothing a host shipped reaches the query log":
    var w: RowBinaryWriter
    w.row("h1", "key-" & Secret, 1, some("note-" & Secret), 0.0)
    ch.client.insertRowBinary("probe", ["host_id", "k", "v", "note",
      "ratio"], w.buf)
    var keys: RowBinaryWriter
    keys.putString("key-" & Secret)
    let found = ch.client.selectWithExternal("SELECT count() FROM probe " &
      "WHERE k IN (SELECT k FROM batch)", [], "batch", [("k", "String")],
      keys.buf)
    check found.strip() == "1"
    # The positive control: a literal in a query's text is logged.
    discard ch.client.execute("SELECT '" & ControlMarker & "'")
    discard ch.client.execute("SYSTEM FLUSH LOGS")
    let logged = ch.client.execute("SELECT countIf(position(query, " &
      "{s:String}) > 0), countIf(position(query, {c:String}) > 0 AND " &
      "position(query, 'query_log') = 0) FROM system.query_log",
      [("param_s", stringParam(Secret)),
      ("param_c", stringParam(ControlMarker))])
    let fields = logged.strip().split('\t')
    # On failure, show which logged queries carried the secret, and how.
    checkpoint ch.client.execute("SELECT type, query_kind, " &
      "substring(query, 1, 300) FROM system.query_log WHERE " &
      "position(query, {s:String}) > 0 AND position(query, 'query_log') = 0 " &
      "FORMAT TSV", [("param_s", stringParam(Secret))])
    check fields.len == 2
    if fields.len == 2:
      check fields[0] == "0"          # no shipped value in any query text
      check fields[1] != "0"          # the control: the log is on

  test "only plain identifiers name a table or a column":
    expect ClickHouseError:
      ch.client.insertRowBinary("probe; DROP TABLE probe", ["k"], "")
    expect ClickHouseError:
      ch.client.insertRowBinary("probe", ["k) SELECT 1 --"], "")
    check ch.client.execute("EXISTS TABLE probe").strip() == "1"

  test "an external-table lookup returns exactly the keys it holds":
    var w: RowBinaryWriter
    for key in Hostile:
      w.row("h1", key, 1, none(string), 0.0)
    ch.client.insertRowBinary("probe", ["host_id", "k", "v", "note",
      "ratio"], w.buf)
    var keys: RowBinaryWriter
    for key in Hostile:
      keys.putString(key)
    keys.putString("absent")
    let answer = ch.client.selectWithExternal("SELECT k FROM probe WHERE " &
      "host_id = {h:String} AND k IN (SELECT k FROM batch) ORDER BY k " &
      "FORMAT JSONEachRow", [("param_h", stringParam("h1"))], "batch",
      [("k", "String")], keys.buf)
    var got: seq[string] = @[]
    for line in answer.strip().splitLines():
      got.add(parseJson(line)["k"].getStr)
    var want = Hostile
    want.sort()
    got.sort()
    check got == want

  test "a typed parameter's value IS logged (why keys never go as one)":
    discard ch.client.execute("SELECT count() FROM probe WHERE k = " &
      "{k:String}", [("param_k", stringParam("param-" & Secret))])
    discard ch.client.execute("SYSTEM FLUSH LOGS")
    let logged = ch.client.execute("SELECT count() FROM system.query_log " &
      "WHERE position(query, {p:String}) > 0 AND " &
      "position(query, 'query_log') = 0",
      [("param_p", stringParam("param-" & Secret))])
    check logged.strip() != "0"
