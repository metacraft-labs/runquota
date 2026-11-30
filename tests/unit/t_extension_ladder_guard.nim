## An extension's ladder is data, and the DDL composed from it runs under a
## guard (RunQuota-Observation-Store.md § Declarations are data).
##
## A ladder used to be SQL text that the client wrote and the daemon ran with
## its own rights on the whole store: one declaration could drop the spine's
## immutability trigger or attach a file of its choosing. What is asserted
## here, each with the mutation it fails under:
##
## * THE COMPOSER keeps client text out of the statement. A default and an
##   allowed value that spell SQL (`'); drop trigger ...; --`) are stored as
##   the text they are, and the trigger survives. Mutation: writing a text
##   literal without doubling its quotes (`sqlLiteral`) runs the injected
##   drop, and the trigger check fails.
## * THE RULES refuse a ladder before anything runs: a key column used as a
##   payload name, a second create, a required added column with no
##   default, a value of the wrong type, a malformed name. Each is answered
##   `refused-format` with nothing written. Mutation: dropping a rule from
##   `ladderProblem` lets that ladder reach SQLite, and its case fails.
## * THE GUARD (`runConfinedSqlScript`) stops a confined statement that
##   reaches past the extension's table: dropping a spine trigger, writing a
##   spine table, attaching a file, ending the transaction, creating an
##   object for another table. Each fails with "not authorized", rolls back
##   whole, and leaves the store as it was; the control (creating, altering
##   and indexing the extension's own table) succeeds through the same
##   call. Mutation: not installing the authorizer lets every hostile
##   statement run, and the trigger, row and file checks fail.
##
## No mocks: a real SQLite store built by the shipped migration ladder.

import std/[options, os, strutils, times, unittest]

import runquota_observation_store

proc scratchDir(name: string): string =
  result = getTempDir() / ("rq-ladder-" & name & "-" &
    $getCurrentProcessId() & "-" & $int64(epochTime() * 1000.0))
  removeDir(result)
  createDir(result)

proc triggerPresent(store: ObservationStore; name: string): bool =
  store.runQuery("select count(*) from sqlite_master where type = " &
    "'trigger' and name = ?;", [sqlText(name)]) == @[@["1"]]

proc probe(steps: varargs[ExtensionStep]): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: "guard_probe", owner: "guard-test",
    schemaVersion: int64(steps.len), steps: @steps)

proc step(ops: varargs[ExtensionOperation]): ExtensionStep =
  ExtensionStep(operations: @ops)

const hostile = "'); drop trigger executions_immutable; --"

suite "an extension ladder is data":
  test "a value that spells SQL is stored as text, and runs nothing":
    let dir = scratchDir("literal")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "o.sqlite3")
    check store.captureEnabled
    check store.triggerPresent("executions_immutable")
    let declaration = probe(step(createTable([
      column("label", ectText, required = true).withDefault(
        textLiteral(hostile)),
      column("kind", ectText, allowed = [textLiteral(hostile),
        textLiteral("plain")])])))
    check store.declareExtension(declaration) == eoCreated
    check store.triggerPresent("executions_immutable")
    # The default is the text as declared, quotes and all.
    let ddl = store.runQuery("select sql from sqlite_master where name = " &
      "'ext_guard_probe';")
    check ddl.len == 1
    check "default '''); drop trigger" in ddl[0][0]

  test "a ladder that breaks a rule is refused before anything runs":
    let dir = scratchDir("rules")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "o.sqlite3")
    check store.captureEnabled
    let good = column("label", ectText)
    let refused = [
      # A key column as a payload name.
      probe(step(createTable([column("host_id", ectText)]))),
      # Two creates.
      probe(step(createTable([good])), step(createTable([good]))),
      # The create is not the first operation of step 0.
      probe(step(createIndex("by_label", ["label"]), createTable([good]))),
      # A required added column without a default.
      probe(step(createTable([good])),
        step(addColumn(column("count", ectInteger, required = true)))),
      # A default of the wrong type.
      probe(step(createTable([column("count", ectInteger).withDefault(
        textLiteral("1"))]))),
      # A blob takes no allowed values.
      probe(step(createTable([column("data", ectBlob,
        allowed = [integerLiteral(1)])]))),
      # A name that is not a lowercase identifier.
      probe(step(createTable([column("Label; drop", ectText)]))),
      # An index over a column the table does not have.
      probe(step(createTable([good]), createIndex("by_x", ["x"]))),
      # A text value with a NUL byte.
      probe(step(createTable([column("label", ectText).withDefault(
        textLiteral("a\0b"))])))]
    for declaration in refused:
      check ladderProblem(declaration.extensionId, declaration.steps).len > 0
      check store.declareExtension(declaration) == eoRefusedFormat
      check not store.extensionTableExists("ext_guard_probe")
      check store.readExtensionRegistry().len == 0
    # The control: the same table, declared by the rules, is created, and a
    # second version adds a column and an index.
    check store.declareExtension(probe(step(createTable([good])))) ==
      eoCreated
    check store.declareExtension(probe(step(createTable([good])),
      step(addColumn(column("count", ectInteger, required = true).withDefault(
        integerLiteral(0))), createIndex("by_label", ["label"])))) ==
      eoMigrated
    check store.captureEnabled

  test "the guard stops a confined statement that reaches past its table":
    let dir = scratchDir("guard")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "o.sqlite3")
    check store.captureEnabled
    check store.insertHost(HostRow(hostId: "h", createdAtUnixMillis: 1,
      lastBootId: "b"))
    let table = "ext_guard_probe"
    let outside = dir / "outside.sqlite3"
    let hostiles = [
      "drop trigger executions_immutable;",
      "delete from hosts;",
      "update hosts set last_boot_id = 'x';",
      "attach database '" & outside & "' as outside;",
      "commit;",
      "savepoint s;",
      "pragma foreign_keys = off;",
      "create table ext_other (x integer);",
      "create index ext_guard_probe__on_hosts on hosts(host_id);",
      "create trigger t before insert on hosts begin select 1; end;",
      "create view v as select 1;",
      "create temp table t (x integer);"]
    for statement in hostiles:
      check not store.runDeclarationScript("begin immediate;\n",
        "create table " & table & " (x integer);\n" & statement & "\n",
        "commit;\n", table)
      checkpoint statement & " -> " & store.lastError
      check "not authorized" in store.lastError
      # ROLLED BACK WHOLE: not even the allowed create before it survived.
      check not store.extensionTableExists(table)
      check store.triggerPresent("executions_immutable")
      check store.runQuery("select last_boot_id from hosts;") == @[@["b"]]
      check not fileExists(outside)
      check store.captureEnabled
    # The control: everything the guard is meant to let through, through the
    # same call.
    check store.runDeclarationScript("begin immediate;\n",
      "create table " & table & " (x integer, host_id text, " &
        "execution_id text, primary key (host_id, execution_id), " &
        "foreign key (host_id, execution_id) references " &
        "executions(host_id, execution_id));\n" &
      "alter table " & table & " add column y text;\n" &
      "create index " & table & "__by_x on " & table & "(x);\n",
      "commit;\n", table), store.lastError
    check store.extensionTableExists(table)
    # And after the confined phase the guard is gone: RunQuota's own
    # bookkeeping in `after` is not confined.
    check store.runDeclarationScript("begin immediate;\n", "",
      "insert into hosts values ('h2', 1, 'b');\ncommit;\n", table),
      store.lastError
