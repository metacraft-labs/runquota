## The hub's host registry: who may ship, as which host, how much a day, and
## no older a format than it shipped before (Fleet-Store § The hub's ingest,
## steps 1, 2 and 4).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * `hosts add` issues a token bound to a fleet name AND a host id at once
##   (so a token stolen before its host's first ship binds nothing the
##   thief chose). The registry keeps only the token's hash: the token's
##   text is in no table and in no logged query. Mutation: the token
##   stored instead of its hash.
## * The token authenticates as its host; a wrong token, an empty one, and
##   the token's HASH presented as a token do not. Mutation: matching the
##   presented value against the stored hash without hashing it.
## * A fleet name is issued once, and a host id is bound to one fleet name
##   (current or former). Mutations: either uniqueness check dropped.
## * `hosts rebind` moves the token to a new host id and keeps the old one as
##   history, no longer bound. Mutation: the old id kept bound.
## * The daily allowance: accepted artifacts' bytes of the current UTC day
##   are summed; one that would pass the allowance is refused
##   `refused-host-quota`; refused artifacts do not count; the next UTC day
##   starts from zero. Mutations: the check dropped; refused batches
##   counted; the day boundary ignored.
## * The minimum format: once a host shipped format N, a format below N is
##   refused `refused-format-downgrade`; N and above are admitted. Refused
##   batches do not raise the minimum. Mutation: the check dropped.
##
## NO MOCKS: a real ClickHouse server holds the registry
## (hub-tests/support/clickhouse_fixture).

import std/[options, strutils, unittest]

import runquota_core/sha256
import runquota_fleet_hub
import support/clickhouse_fixture

const
  Database = "runquota_fleet"
  Day = 86_400_000'i64
  Noon = 20_000'i64 * Day + Day div 2
    ## Midday of some UTC day, as Unix milliseconds.

proc batch(host: RegisteredHost; bytes, version, at: int64;
           outcome = "accepted"): IngestBatch =
  IngestBatch(fleetName: host.fleetName, hostId: host.hostId,
    receivedAtUnixMillis: at, digest: "d" & $at & "-" & $bytes,
    artifactBytes: bytes, formatVersion: version, outcome: outcome)

suite "the hub's host registry":
  var ch: ClickHouseFixture
  var db: ClickHouse
  setup:
    ch = startClickHouse()
    doAssert createFleetSchema(ch.client, Database) == ""
    db = ch.client
    db.database = Database
  teardown:
    ch.stop()

  test "a token is issued bound to a host, and only its hash is kept":
    let token = db.addHost("build-01", "host-aaa", Noon)
    check token.len >= 64
    let registry = db.loadRegistry()
    let found = registry.authenticate(token)
    check found.isSome
    if found.isSome:
      check found.get.fleetName == "build-01"
      check found.get.hostId == "host-aaa"
      check found.get.dailyAllowanceBytes == defaultDailyAllowanceBytes
    # The token's text is nowhere on the server: not in the registry, not in
    # the query log. Its hash is in the registry (the positive control for
    # the search itself).
    discard db.execute("SYSTEM FLUSH LOGS")
    let hashed = sha256Hex(token)
    for (what, query) in [
        ("registry", "SELECT * FROM host_registry FORMAT TSV"),
        ("query log", "SELECT query FROM system.query_log FORMAT TSV")]:
      let text = db.execute(query)
      checkpoint what
      check token notin text
    check hashed in db.execute("SELECT * FROM host_registry FORMAT TSV")

  test "a wrong token, an empty one, or the stored hash do not authenticate":
    let token = db.addHost("build-01", "host-aaa", Noon)
    let registry = db.loadRegistry()
    check registry.authenticate(token).isSome           # the positive control
    check registry.authenticate("").isNone
    check registry.authenticate(token & "x").isNone
    check registry.authenticate(token[0 ..< token.len - 1]).isNone
    check registry.authenticate(sha256Hex(token)).isNone

  test "two hosts get two tokens, each authenticating as its own host":
    let a = db.addHost("build-01", "host-aaa", Noon)
    let b = db.addHost("build-02", "host-bbb", Noon)
    check a != b
    let registry = db.loadRegistry()
    check registry.authenticate(a).get.hostId == "host-aaa"
    check registry.authenticate(b).get.hostId == "host-bbb"

  test "a fleet name is issued once, and a host id bound to one name":
    discard db.addHost("build-01", "host-aaa", Noon)
    expect RegistryError:
      discard db.addHost("build-01", "host-zzz", Noon)
    expect RegistryError:
      discard db.addHost("build-02", "host-aaa", Noon)
    for bad in ["", "has space", "semi;colon", "x".repeat(200)]:
      checkpoint "fleet name " & bad
      expect RegistryError:
        discard db.addHost(bad, "host-ccc", Noon)
      checkpoint "host id " & bad
      expect RegistryError:
        discard db.addHost("build-03", bad, Noon)
    check db.loadRegistry().hosts.len == 1

  test "rebind moves the token to a new host id and keeps the old as history":
    let token = db.addHost("build-01", "host-aaa", Noon)
    db.rebindHost("build-01", "host-new", Noon + 1)
    let registry = db.loadRegistry()
    let host = registry.authenticate(token)
    check host.isSome
    if host.isSome:
      check host.get.hostId == "host-new"
      check host.get.formerHostIds == @["host-aaa"]
      check host.get.isBound("host-new")
      check not host.get.isBound("host-aaa")
    # The old id stays taken: no other fleet name may bind it.
    expect RegistryError:
      discard db.addHost("build-02", "host-aaa", Noon)
    expect RegistryError:
      db.rebindHost("no-such-host", "host-x", Noon)
    expect RegistryError:
      db.rebindHost("build-01", "host-new", Noon + 2)

  test "the daily allowance: accepted bytes of the UTC day, nothing else":
    discard db.addHost("build-01", "host-aaa", Noon, dailyAllowanceBytes = 1000)
    let host = db.loadRegistry().hosts[0]
    check db.admit(host, 600, 15, Noon).refusal == adAdmitted
    db.recordBatch(batch(host, 600, 15, Noon))
    # A refused batch, however large, does not count.
    db.recordBatch(batch(host, 900, 15, Noon + 1, "refused-schema"))
    check db.admit(host, 400, 15, Noon + 2).refusal == adAdmitted
    let over = db.admit(host, 401, 15, Noon + 2)
    check over.refusal == adHostQuota
    check $over.refusal == "refused-host-quota"
    # Yesterday's bytes do not count today, and today's not tomorrow.
    db.recordBatch(batch(host, 1000, 15, Noon - Day))
    check db.admit(host, 400, 15, Noon + 3).refusal == adAdmitted
    let tomorrow = Noon - Noon mod Day + Day
    check db.admit(host, 1000, 15, tomorrow).refusal == adAdmitted
    check db.admit(host, 1001, 15, tomorrow).refusal == adHostQuota

  test "each host's allowance is its own":
    discard db.addHost("build-01", "host-aaa", Noon, dailyAllowanceBytes = 1000)
    discard db.addHost("build-02", "host-bbb", Noon, dailyAllowanceBytes = 1000)
    let registry = db.loadRegistry()
    let a = registry.hosts[0]
    let b = registry.hosts[1]
    db.recordBatch(batch(a, 1000, 15, Noon))
    check db.admit(a, 1, 15, Noon).refusal == adHostQuota
    check db.admit(b, 1000, 15, Noon).refusal == adAdmitted

  test "a host cannot step back to an older format than it shipped":
    discard db.addHost("build-01", "host-aaa", Noon)
    let host = db.loadRegistry().hosts[0]
    check db.admit(host, 1, 14, Noon).refusal == adAdmitted
    # A refused newer batch does not raise the minimum.
    db.recordBatch(batch(host, 1, 16, Noon, "refused-unknown-format"))
    db.recordBatch(batch(host, 1, 15, Noon))
    let back = db.admit(host, 1, 14, Noon)
    check back.refusal == adFormatDowngrade
    check $back.refusal == "refused-format-downgrade"
    check db.admit(host, 1, 15, Noon).refusal == adAdmitted
    check db.admit(host, 1, 16, Noon).refusal == adAdmitted
