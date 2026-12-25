## A Windows owner's principal (a SID) is redacted by the `default` and
## `strict` exports, and merge treats a redacted principal as the weaker
## side (docs/database.md, "Export and redaction" and "Merge").
##
## WHY. A SID names a person's account and its domain, as `users.name` does,
## so a policy that redacts names redacts it too. A POSIX principal is the
## decimal uid, which `owner_uid` already equals, so it is kept: redacting
## it would hide nothing. Merge compares principals to refuse an owner-id
## collision; a token carries no principal to compare, so it matches any
## principal of the same owner id and never replaces a real one, and two
## real, different principals are still refused.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * `default` and `strict` replace a SID principal by an `owner-principal`
##   token and count the category in the manifest; a uid principal is kept;
##   `none` keeps both. Mutation: the SID condition dropped (the uid
##   principal is tokenized too); the category not applied (the SID ships).
## * Merging a `default` export back into the store it came from, and the
##   store into a copy of that export, both succeed, and the merged row
##   holds the REAL principal either way. Mutations: the collision check
##   still comparing tokens (refused); the upsert taking the source's
##   principal unconditionally (the token wins in one order).
## * Two real, different principals under one owner id are still refused,
##   naming both. Mutation: the token exemption applied to every principal.
## * A token is accepted only when PROVEN to stand for the real principal it
##   meets: the token is recomputed from it, and the principal must derive
##   the row's owner id. A crafted token, a principal that does not derive
##   the owner id, and two different tokens are refused; two equal tokens
##   merge. Mutation: the proof dropped (any token matches).
## * The store's own trigger lets a token become the real principal, and
##   refuses every other change of a principal or its kind. Mutation: the
##   trigger left as it was (token -> real is refused). A store rewound to
##   schema version 14, with its old trigger, gets the new one on reopening.
##
## NO MOCKS: real SQLite files written by the store's own code.

import std/[options, os, strutils, tempfiles, unittest]

import runquota_core/owner_id
import runquota_observation_store

const
  Sid = "S-1-5-21-1004336348-1177238915-682003330-1001"
  UidOwner = 1001'i64

let SidOwner = ownerIdFromSid(Sid)
  ## Derived, as the daemon derives it: merge now checks that a principal
  ## that replaces a token derives the row's owner id.

proc scalar(path, sql: string): string =
  let outcome = runSqlite(path, sql)
  doAssert outcome.ok, sql & ": " & outcome.error
  outcome.output.strip()

proc storeWithOwners(path: string) =
  let store = openObservationStore(path)
  doAssert store.captureEnabled, store.report
  doAssert store.recordUser(SidOwner, pkSid, Sid, some("CORP\\alice"), 1)
  doAssert store.recordUser(UidOwner, pkUid, $UidOwner, some("bob"), 1)

proc copyStore(source, destination: string) =
  ## A consistent copy, write-ahead log included. Copying the main file
  ## alone can miss rows that are still in the `-wal` file, and the copy
  ## would then hold no such owner at all.
  doAssert runSqlite(source, "vacuum into " & encodeText(destination) &
    ";").ok

proc principalOf(path: string; owner: int64): string =
  scalar(path, "select principal from users where owner_uid = " & $owner &
    ";")

suite "a SID principal is redacted, and merge treats the token as weaker":
  test "default and strict redact a SID principal and keep a uid":
    let dir = createTempDir("rq_sid_export_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let source = dir / "local.sqlite"
    storeWithOwners(source)
    for policy in [rpDefault, rpStrict]:
      let copy = dir / ($policy & ".sqlite")
      let report = exportObservationStore(source, copy, policy)
      check report.outcome == xoExported
      checkpoint report.detail
      check principalOf(copy, SidOwner).startsWith(
        "[redacted:owner-principal:")
      check principalOf(copy, UidOwner) == $UidOwner
      check rcOwnerPrincipal in report.categories
      check report.counts[rcOwnerPrincipal] == 1
      check Sid notin readFile(copy)
    let plain = dir / "none.sqlite"
    check exportObservationStore(source, plain, rpNone).outcome == xoExported
    check principalOf(plain, SidOwner) == Sid

  test "merge keeps the real principal in either order":
    let dir = createTempDir("rq_sid_merge_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let local = dir / "local.sqlite"
    storeWithOwners(local)
    let exported = dir / "export.sqlite"
    check exportObservationStore(local, exported, rpDefault).outcome ==
      xoExported
    # The export into the store it came from: the token is the weaker side.
    let intoReal = dir / "into-real.sqlite"
    copyStore(local, intoReal)
    check principalOf(intoReal, SidOwner) == Sid # the copy holds it
    let first = mergeObservationStores(intoReal, exported)
    checkpoint first.detail
    check first.outcome == moMerged
    check principalOf(intoReal, SidOwner) == Sid
    # The store into the export: the real principal replaces the token.
    let intoToken = dir / "into-token.sqlite"
    copyStore(exported, intoToken)
    check principalOf(intoToken, SidOwner).startsWith("[redacted:")
    let second = mergeObservationStores(intoToken, local)
    checkpoint second.detail
    check second.outcome == moMerged
    check principalOf(intoToken, SidOwner) == Sid

  test "two real, different principals under one owner id are refused":
    let dir = createTempDir("rq_sid_collision_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let a = dir / "a.sqlite"
    let b = dir / "b.sqlite"
    storeWithOwners(a)
    let other = openObservationStore(b)
    doAssert other.captureEnabled, other.report
    doAssert other.recordUser(SidOwner, pkSid, Sid & "9", some("CORP\\eve"),
      1)
    let report = mergeObservationStores(a, b)
    check report.outcome == moRefusedOwners
    check "owner id collision" in report.detail
    check principalOf(a, SidOwner) == Sid

  test "the store lets a token become the real principal, and nothing else":
    let dir = createTempDir("rq_sid_trigger_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "s.sqlite"
    storeWithOwners(path)
    let token = "[redacted:owner-principal:0123456789abcdef]"
    let other = SidOwner + 1
    # A row as a merged-in export leaves it: the principal is a token.
    check runSqlite(path, "insert into users (owner_uid, principal_kind, " &
      "principal, name, first_seen_at_unix_millis, " &
      "name_updated_at_unix_millis) values (" & $other & ", 'sid', " &
      encodeText(token) & ", null, 1, null);").ok
    # Token -> real: allowed, once.
    check runSqlite(path, "update users set principal = " &
      encodeText(Sid & "7") & " where owner_uid = " & $other & ";").ok
    check principalOf(path, other) == Sid & "7"
    # Real -> token, and real -> another real: refused.
    check not runSqlite(path, "update users set principal = " &
      encodeText(token) & " where owner_uid = " & $other & ";").ok
    check not runSqlite(path, "update users set principal = " &
      encodeText(Sid & "8") & " where owner_uid = " & $other & ";").ok
    check principalOf(path, other) == Sid & "7"
    # The owner id never moves: a change only the trigger can refuse (the
    # new id is in the SID range, so the CHECK constraint allows it).
    let moved = runSqlite(path, "update users set owner_uid = " &
      $(other + 1) & " where owner_uid = " & $other & ";")
    check not moved.ok
    check "owner id collision" in moved.error

  test "a token is the weaker side only when proven to stand for the principal":
    let dir = createTempDir("rq_sid_proof_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let local = dir / "local.sqlite"
    storeWithOwners(local)
    proc withPrincipal(name, principal: string): string =
      result = dir / name
      copyStore(local, result)
      doAssert runSqlite(result, "drop trigger users_principal_is_immutable;" &
        "\nupdate users set principal = " & encodeText(principal) &
        " where owner_uid = " & $SidOwner & ";").ok
    let real = redactionToken(rcOwnerPrincipal, Sid)
    # A crafted token, and the genuine token of another SID: refused.
    for i, bad in ["[redacted:owner-principal:0123456789abcdef]",
                   redactionToken(rcOwnerPrincipal, Sid & "9")]:
      let target = withPrincipal("bad-" & $i & ".sqlite", Sid)
      let source = withPrincipal("src-" & $i & ".sqlite", bad)
      let report = mergeObservationStores(target, source)
      check report.outcome == moRefusedOwners
    # The right token, but on an owner id the SID does not derive: refused.
    let wrongId = SidOwner + 5
    let a = dir / "wrong-id-a.sqlite"
    let b = dir / "wrong-id-b.sqlite"
    for (path, principal) in [(a, real), (b, Sid)]:
      let st = openObservationStore(path)
      doAssert st.captureEnabled, st.report
      doAssert runSqlite(path, "insert into users (owner_uid, " &
        "principal_kind, principal, name, first_seen_at_unix_millis, " &
        "name_updated_at_unix_millis) values (" & $wrongId & ", 'sid', " &
        encodeText(principal) & ", null, 1, null);").ok
    check mergeObservationStores(a, b).outcome == moRefusedOwners
    # Two equal tokens merge; two different ones are refused.
    let tokA = withPrincipal("tok-a.sqlite", real)
    check mergeObservationStores(tokA, withPrincipal("tok-b.sqlite",
      real)).outcome == moMerged
    let tokC = withPrincipal("tok-c.sqlite", real)
    check mergeObservationStores(tokC, withPrincipal("tok-d.sqlite",
      redactionToken(rcOwnerPrincipal, Sid & "9"))).outcome ==
      moRefusedOwners

  test "a store at schema 14, with the old trigger, gets the new one":
    let dir = createTempDir("rq_sid_v14_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let path = dir / "s.sqlite"
    storeWithOwners(path)
    closePooledConnections()
    # Rewind: the version-6 trigger back, what later versions added removed
    # (version 16's two columns on fleet_shipping, version 17's
    # fleet_erasure and its journal triggers on fleet_consent, version 18's
    # benchmark tables, version 19's six columns on executions), and the
    # version number to 14, so the reopen runs
    # every migration from 15 on as a real version-14 store would.
    check runSqlite(path, "alter table executions drop column " &
      "capture_reason;\nalter table executions drop column " &
      "stated_memory_bytes;\nalter table executions drop column " &
      "leaf_swap_peak_bytes;\nalter table executions drop column " &
      "leaf_peak_bytes;\nalter table executions drop column " &
      "need_covers_run;\nalter table executions drop column " &
      "need_bytes;\ndrop table benchmark_results;\n" &
      "drop table benchmark_records;\n" &
      "drop table fleet_erasure;\n" &
      "drop trigger fleet_consent__fleet_journal;\n" &
      "drop trigger fleet_consent_closed__fleet_journal;\n" &
      "alter table fleet_shipping drop column " &
      "deferring_since_unix_millis;\nalter table fleet_shipping drop " &
      "column forced_after_deferral;\n" &
      "drop trigger users_principal_is_immutable;\n" &
      "create trigger users_principal_is_immutable before update of " &
      "owner_uid, principal_kind, principal on users when new.owner_uid " &
      "is not old.owner_uid or new.principal_kind is not " &
      "old.principal_kind or new.principal is not old.principal begin " &
      "select raise(abort, 'old trigger'); end;\n" &
      "insert into users (owner_uid, principal_kind, principal, name, " &
      "first_seen_at_unix_millis, name_updated_at_unix_millis) values (" &
      $(SidOwner + 1) & ", 'sid', " & encodeText(redactionToken(
      rcOwnerPrincipal, Sid & "1")) & ", null, 1, null);\n" &
      "pragma user_version = 14;").ok
    check not runSqlite(path, "update users set principal = 'x' where " &
      "owner_uid = " & $(SidOwner + 1) & ";").ok # the old trigger
    let reopened = openObservationStore(path)
    check reopened.captureEnabled
    check scalar(path, "pragma user_version;") == $spineSchemaVersion
    check runSqlite(path, "update users set principal = " &
      encodeText(Sid & "1") & " where owner_uid = " & $(SidOwner + 1) &
      ";").ok
