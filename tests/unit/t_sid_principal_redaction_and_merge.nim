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
## * The store's own trigger lets a token become the real principal, and
##   refuses every other change of a principal or its kind. Mutation: the
##   trigger left as it was (token -> real is refused). A store migrated
##   from schema version 14 gets the same trigger from the same statement
##   (`t_observation_store_migration` checks the ladder).
##
## NO MOCKS: real SQLite files written by the store's own code.

import std/[options, os, strutils, tempfiles, unittest]

import runquota_observation_store

const
  Sid = "S-1-5-21-1004336348-1177238915-682003330-1001"
  SidOwner = 4611686018427387904'i64 + 777
  UidOwner = 1001'i64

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
    check principalOf(intoReal, SidOwner) == Sid      # the copy holds it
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
    # The owner id and the kind never move, token or not.
    check not runSqlite(path, "update users set principal_kind = 'uid' " &
      "where owner_uid = " & $SidOwner & ";").ok
