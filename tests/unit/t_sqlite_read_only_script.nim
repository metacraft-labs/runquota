## `runReadOnlyScript` reads a SQLite file nobody vouches for and can do
## nothing but read it (the fleet hub reads what hosts ship with it).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
## Each layer is tested where only IT stands between the script and harm,
## so a layer that stopped working is seen even while the others hold.
##
## * Reading works: tables, the schema, the allowed pragmas.
## * The READ-ONLY OPEN alone refuses `pragma user_version = 5` (an allowed
##   pragma, so the authorizer lets it through), and the file's bytes do not
##   change. Mutation: the file opened read-write.
## * The AUTHORIZER alone refuses `pragma journal_mode` (reading it writes
##   nothing, so the read-only open would allow it). Mutation: the
##   authorizer allowing every action.
## * Writes, ATTACH and `load_extension` fail.
## * A file that is not a database fails cleanly; a missing one fails
##   without being created.
##
## NO MOCKS: real SQLite files and the real library.

import std/[os, strutils, tempfiles, unittest]

import runquota_core/sqlite_inproc

suite "a read-only script over a file nobody vouches for":
  var dir = ""
  var path = ""
  setup:
    dir = createTempDir("rq_readonly_", "")
    path = dir / "f.sqlite"
    doAssert runSqlScript(path, "create table t (k text primary key, " &
      "v integer); insert into t values ('a', 1), ('b', 2);").ok
    closePooledConnections()
  teardown:
    removeDir(dir)

  test "reads tables, the schema and the allowed pragmas":
    let r = runReadOnlyScript(path, "select k || ':' || v from t order " &
      "by k; select name from sqlite_master where type = 'table'; " &
      "pragma user_version; select name from pragma_table_info('t') " &
      "order by cid;")
    checkpoint r.error
    check r.ok
    check r.output.strip().splitLines() == @["a:1", "b:2", "t", "0", "k", "v"]

  test "the read-only open alone refuses an assignment pragma":
    let before = readFile(path)
    let r = runReadOnlyScript(path, "pragma user_version = 5;")
    check not r.ok
    check readFile(path) == before
    check runReadOnlyScript(path, "pragma user_version;").output.strip() ==
      "0"

  test "the authorizer alone refuses a pragma that is not listed":
    let r = runReadOnlyScript(path, "pragma journal_mode;")
    check not r.ok

  test "writes, attach and load_extension fail":
    let before = readFile(path)
    check not runReadOnlyScript(path, "insert into t values ('c', 3);").ok
    check not runReadOnlyScript(path, "attach database " &
      "'" & dir / "other.sqlite" & "' as o;").ok
    check not fileExists(dir / "other.sqlite")
    check not runReadOnlyScript(path, "select load_extension('x');").ok
    check readFile(path) == before

  test "a file that is not a database, or no file, fails cleanly":
    writeFile(dir / "junk.sqlite", "this is not a database file at all")
    check not runReadOnlyScript(dir / "junk.sqlite", "select 1;").ok
    check not runReadOnlyScript(dir / "absent.sqlite", "select 1;").ok
    check not fileExists(dir / "absent.sqlite")
