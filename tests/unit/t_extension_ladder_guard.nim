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
##   literal without doubling its quotes (`sqlLiteral`) ends the literal
##   early; the guard then denies the injected drop, so the declaration is
##   not `created` and the case fails there.
## * THE RULES refuse a ladder before anything runs: a key column used as a
##   payload name, a second create, a required added column with no
##   default, an added column in step 0, a value of the wrong type, a
##   default outside its own allowed values, a malformed name, an SQLite
##   keyword or a row-id alias as a name. Each is answered `refused-format`
##   with nothing written, and an id holding `__` is `refused-identifier`. Mutation: dropping a rule from
##   `ladderProblem` lets that ladder reach SQLite, and its case fails.
## * THE GUARD (`runConfinedSqlScript`) stops a confined statement that
##   reaches past the extension's table: dropping a spine trigger, writing a
##   spine table, attaching a file, ending the transaction, creating an
##   object for another table. Each fails with "not authorized", rolls back
##   whole, and leaves the store as it was; the control (creating, altering
##   and indexing the extension's own table) succeeds through the same
##   call, and so does a declared migration that adds a column with allowed
##   values and an index -- the actions SQLite itself takes for those
##   (the primary key's automatic index, the reindex that fills a new
##   index, `pragma quick_check` after an added CHECK) are the table's own.
##   Mutation: denying any of them fails the controls.
## * THE SHAPE CHECK still refuses a table that is not joined to the spine:
##   a table an old SQL ladder created without the foreign key is refused
##   as `refused-shape` when a declaration migrates it. Mutation: dropping
##   the shape gate from the migrate script answers `migrated`. Mutation: not installing the authorizer lets every hostile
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
        textLiteral("a\0b"))]))),
      # An added column in step 0, after the create.
      probe(step(createTable([good]), addColumn(column("x", ectText)))),
      # A default outside the column's own allowed values.
      probe(step(createTable([column("kind", ectText,
        allowed = [textLiteral("a")]).withDefault(textLiteral("b"))]))),
      # An SQLite keyword, and a name of the row id.
      probe(step(createTable([column("order", ectText)]))),
      probe(step(createTable([column("rowid", ectInteger)]))),
      # A leading underscore, which no row could name.
      probe(step(createTable([column("_x", ectText)])))]
    for declaration in refused:
      check ladderProblem(declaration.extensionId, declaration.steps).len > 0
      check store.declareExtension(declaration) == eoRefusedFormat
      check not store.extensionTableExists("ext_guard_probe")
      check store.readExtensionRegistry().len == 0
    # An id holding `__` could name another extension's index as its table.
    check store.declareExtension(ExtensionDeclaration(extensionId: "a__b",
      owner: "guard-test", schemaVersion: 1,
      steps: @[step(createTable([good]))])) == eoRefusedIdentifier
    # The control: the same table, declared by the rules, is created, and a
    # second version adds a column with allowed values and an index.
    check store.declareExtension(probe(step(createTable([good])))) ==
      eoCreated
    check store.declareExtension(probe(step(createTable([good])),
      step(addColumn(column("kind", ectText, required = true,
        allowed = [textLiteral("a"), textLiteral("b")]).withDefault(
          textLiteral("a"))), createIndex("by_label", ["label"],
        unique = false)))) == eoMigrated
    check store.runQuery("select count(*) from sqlite_master where " &
      "name = 'ext_guard_probe__by_label';") == @[@["1"]]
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
    let controlRan = store.runDeclarationScript("begin immediate;\n",
      "create table " & table & " (x integer, host_id text, " &
        "execution_id text, primary key (host_id, execution_id), " &
        "foreign key (host_id, execution_id) references " &
        "executions(host_id, execution_id));\n" &
      "alter table " & table & " add column y text;\n" &
      "create index " & table & "__by_x on " & table & "(x);\n",
      "commit;\n", table)
    checkpoint store.lastError
    check controlRan
    check store.extensionTableExists(table)
    # And after the confined phase the guard is gone: RunQuota's own
    # bookkeeping in `after` is not confined.
    let afterRan = store.runDeclarationScript("begin immediate;\n", "",
      "insert into hosts values ('h2', 1, 'b');\ncommit;\n", table)
    checkpoint store.lastError
    check afterRan

  test "a table not joined to the spine is refused when a declaration migrates it":
    let dir = scratchDir("shape")
    defer:
      closePooledConnections()
      removeDir(dir)
    let store = openObservationStore(dir / "o.sqlite3")
    check store.captureEnabled
    # What an old SQL ladder could leave: keyed, but no foreign key to
    # `executions`, and registered at version 1.
    check store.runStatement("create table ext_legacy (host_id text not " &
      "null, execution_id text not null, label text, primary key " &
      "(host_id, execution_id));\ninsert into extension_registry values " &
      "('legacy', 1, 'guard-test', 'ext_legacy', 1);")
    let v2 = ExtensionDeclaration(extensionId: "legacy", owner: "guard-test",
      schemaVersion: 2, steps: @[step(createTable([column("label", ectText)])),
        step(addColumn(column("extra", ectText)))])
    check store.declareExtension(v2) == eoRefusedShape
    # Rolled back: the column was not added.
    check store.runQuery("select count(*) from pragma_table_info(" &
      "'ext_legacy') where name = 'extra';") == @[@["0"]]
    check store.captureEnabled
