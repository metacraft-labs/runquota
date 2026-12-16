## Extension declarations as data: the ladder's rules and the composer.
##
## A declaration is a list of steps of three operations, and RunQuota writes
## every statement of the extension table's DDL itself. This file pins the
## composed DDL for a ladder that uses every feature, and one refusal per rule
## a declaration must keep, each with the rule it breaks named in the
## refusal. The composed DDL is also run against a real
## SQLite database, so the text is SQL SQLite accepts and builds the shape
## the store's shape gate requires.
##
## NO MOCKS: pure functions over values, and the real SQLite library.

import std/[os, strutils, unittest]

import runquota_codec
import runquota_ladder
import runquota_protocol
import runquota_core
import runquota_core/sqlite_inproc

proc text(value: string): LadderValue = ladderText(value)
proc int64Cell(value: int64): LadderValue = ladderInt(value)
proc realCell(value: float64): LadderValue = ladderReal(value)

proc fullLadder(): seq[LadderStep] =
  @[
    @[createTable([
        ladderColumn("suite", lctText, required = true, releasable = true),
        ladderColumn("status", lctText).withAllowed(
          [text("pass"), text("fail"), text("it's")]),
        ladderColumn("weight", lctReal).withDefault(realCell(1.0)),
        ladderColumn("payload", lctBlob)]),
      createIndex("by_suite", ["suite", "host_id"])],
    @[addColumn(ladderColumn("attempt", lctInteger, required = true)
      .withDefault(int64Cell(1))),
      addColumn(ladderColumn("outcome", lctText)
      .withAllowed([text("ok"), text("bad")])),
      createIndex("by_attempt", ["attempt"], unique = false)]]

suite "extension ladder":
  test "the composed DDL is RunQuota's, step by step":
    let steps = fullLadder()
    check ladderRefusal("ladder_probe", steps, 2) == ""
    let composed = composeSteps("ladder_probe", steps, 0, 2)
    check composed.len == 2
    check composed[0] ==
      "create table ext_ladder_probe (host_id text not null, execution_id text " &
      "not null, suite text not null, status text check (status in ('pass', " &
      "'fail', 'it''s')), weight real default 1.0, payload blob, primary key " &
      "(host_id, execution_id), foreign key (host_id, execution_id) " &
      "references executions(host_id, execution_id));\n" &
      "create index ext_ladder_probe__by_suite on ext_ladder_probe (suite, host_id);"
    check composed[1] ==
      "alter table ext_ladder_probe add column attempt integer not null " &
      "default 1;\n" &
      "alter table ext_ladder_probe add column outcome text check (outcome in " &
      "('ok', 'bad'));\n" &
      "create index ext_ladder_probe__by_attempt on ext_ladder_probe (attempt);"
    # A later version composes only the steps after the stored one.
    check composeSteps("ladder_probe", steps, 1, 2) == @[composed[1]]
    check releasableColumns(steps, 2) == @["suite"]

  test "the composed DDL runs in SQLite and has the spine's shape":
    let path = getTempDir() & "/rq-ladder-" & $getCurrentProcessId() &
      ".sqlite"
    removeFile(path)
    defer: removeFile(path)
    let spine = "create table executions (host_id text not null, " &
      "execution_id text not null, primary key (host_id, execution_id));\n"
    let composed = composeSteps("ladder_probe", fullLadder(), 0, 2)
    check runSqlScript(path, spine & composed.join("\n")).ok
    let shape = runSqlScript(path,
      "select group_concat(name, ',') from (select name from " &
      "pragma_table_info('ext_ladder_probe') where pk > 0 order by pk);\n" &
      "select count(distinct id) from pragma_foreign_key_list('ext_ladder_probe') " &
      "where \"table\" = 'executions';")
    check shape.ok
    check shape.output.splitLines()[0].strip() == "host_id,execution_id"
    check shape.output.splitLines()[1].strip() == "1"

  test "each rule refuses, naming what broke it":
    let good = createTable([ladderColumn("a", lctText)])
    template refused(id: string; steps: seq[LadderStep]; upTo: int;
                     needle: string) =
      let why = ladderRefusal(id, steps, upTo)
      checkpoint why
      check needle in why
    refused("Bad", @[@[good]], 1, "not an identifier")
    refused("a__b", @[@[good]], 1, "not an identifier")
    refused("ok", @[@[good]], 2, "needs 2 steps")
    refused("ok", @[], 0, "at least one step")
    refused("ok", @[@[addColumn(ladderColumn("a", lctText))]], 1,
      "must begin by creating the table")
    refused("ok", @[@[good], @[good]], 2, "nowhere else")
    refused("ok", @[@[good, good]], 1, "nowhere else")
    refused("ok", @[@[createTable([ladderColumn("Name", lctText)])]], 1,
      "not an identifier")
    refused("ok", @[@[createTable([ladderColumn("host_id", lctText)])]], 1,
      "key column")
    refused("ok", @[@[createTable([ladderColumn("select", lctText)])]], 1,
      "keyword")
    refused("ok", @[@[createTable([ladderColumn("rowid", lctInteger)])]], 1,
      "row id")
    refused("ok", @[@[createTable([ladderColumn("a", lctText),
      ladderColumn("a", lctText)])]], 1, "declared twice")
    refused("ok", @[@[good], @[addColumn(ladderColumn("a", lctText))]], 2,
      "declared twice")
    refused("ok", @[@[createTable([ladderColumn("n", lctInteger)
      .withDefault(text("1"))])]], 1, "not of its type")
    refused("ok", @[@[createTable([ladderColumn("n", lctInteger)
      .withAllowed([text("x")])])]], 1, "not of its type")
    refused("ok", @[@[createTable([ladderColumn("n", lctInteger)
      .withAllowed([int64Cell(1)]).withDefault(int64Cell(2))])]], 1,
      "not an allowed value")
    refused("ok", @[@[createTable([ladderColumn("r", lctReal)
      .withDefault(realCell(Inf))])]], 1, "not of its type")
    refused("ok", @[@[createTable([ladderColumn("b", lctBlob)
      .withDefault(text("x"))])]], 1, "not of its type")
    refused("ok", @[@[createTable([ladderColumn("t", lctText)
      .withDefault(text("a\0b"))])]], 1, "NUL")
    refused("ok", @[@[good], @[addColumn(ladderColumn("n", lctInteger,
      required = true))]], 2, "needs a default")
    refused("ok", @[@[good, createIndex("i", ["missing"])]], 1,
      "does not have at that step")
    refused("ok", @[@[good, createIndex("i", ["a"]),
      createIndex("i", ["a"])]], 1, "declared twice")
    refused("ok", @[@[good, createIndex("Bad", ["a"])]], 1,
      "not an identifier")
    refused("ok", @[@[good, createIndex("i", [])]], 1, "1 to 16 columns")
    # The control: the same shapes, each written legally, are accepted.
    check ladderRefusal("ok", @[@[good, createIndex("i", ["a"])],
      @[addColumn(ladderColumn("n", lctInteger, required = true)
      .withDefault(int64Cell(0)))]], 2) == ""

  test "literals are RunQuota's encoding, not the client's text":
    check sqlLiteral(text("a'b")) == "'a''b'"
    check sqlLiteral(int64Cell(-7)) == "-7"
    check sqlLiteral(realCell(2.0)) == "2.0"
    check sqlLiteral(realCell(0.5)) == "0.5"

suite "the declaration guard":
  # THE SECOND LINE. The composer above is the first: a declaration carries
  # no SQL. The guard is SQLite's authorizer around the composed steps, so a
  # composer that ever produced a statement reaching past the extension's
  # own table would still be stopped. Each hostile statement below is what a
  # broken composer could emit; each must be refused, the transaction rolled
  # back whole, and the store left as it was.
  let path = getTempDir() & "/rq-guard-" & $getCurrentProcessId() & ".sqlite"
  let planted = getTempDir() & "/rq-guard-planted-" & $getCurrentProcessId() &
    ".sqlite"
  const spine = "create table executions (host_id text not null, " &
    "execution_id text not null, primary key (host_id, execution_id));\n" &
    "create trigger executions_immutable before update on executions " &
    "begin select raise(abort, 'immutable'); end;\n" &
    "create table extension_registry (extension_id text primary key);\n"

  proc objects(): string =
    runSqlScript(path, "select group_concat(name, ',') from (select name " &
      "from sqlite_master order by name);").output.strip()

  setup:
    removeFile(path)
    removeFile(planted)
    doAssert runSqlScript(path, spine).ok
  teardown:
    removeFile(path)
    removeFile(planted)

  test "the composed DDL of every operation passes the guard":
    let composed = composeSteps("ladder_probe", fullLadder(), 0, 2)
    let outcome = runGuardedDeclaration(path, "begin immediate;",
      composed.join("\n"),
      "insert into extension_registry values ('ladder_probe');\ncommit;",
      "ext_ladder_probe")
    checkpoint outcome.error
    check outcome.ok
    check objects() == "executions,executions_immutable,ext_ladder_probe," &
      "ext_ladder_probe__by_attempt,ext_ladder_probe__by_suite," &
      "extension_registry,sqlite_autoindex_executions_1," &
      "sqlite_autoindex_ext_ladder_probe_1,sqlite_autoindex_extension_registry_1"

  test "a statement reaching past the extension's table is refused whole":
    let before = objects()
    let create = composeSteps("ladder_probe", fullLadder(), 0, 1)[0]
    let hostiles = [
      "create table other (x integer);",
      "drop trigger executions_immutable;",
      "attach database '" & planted & "' as p;",
      "insert into executions values ('h', 'e');",
      "update extension_registry set extension_id = 'x';",
      "create index ext_ladder_probe__x on executions (host_id);",
      "alter table executions add column x integer;",
      "create view v as select * from executions;",
      "create trigger t after insert on ext_ladder_probe begin " &
        "delete from executions; end;",
      "pragma writable_schema = 1;",
      "pragma quick_check(executions);",
      "select load_extension('/nonexistent');",
      "commit;",
      "savepoint s;",
      # The DEFAULT and CHECK of an added column are stored as schema text
        # and run later without the authorizer being asked; the guard's
        # expression check refuses any expression the composer does not
        # write there.
      "alter table ext_ladder_probe add column b text default (randomblob(5));",
      "alter table ext_ladder_probe add column c text check (c in " &
        "(randomblob(3)));",
      "alter table ext_ladder_probe add column d text default " &
        "(load_extension('/nonexistent'));",
      "alter table ext_ladder_probe add column e text check (e in " &
        "(select name from sqlite_master));"]
    for hostile in hostiles:
      let outcome = runGuardedDeclaration(path, "begin immediate;",
        create & "\n" & hostile,
        "insert into extension_registry values ('ladder_probe');\ncommit;",
        "ext_ladder_probe")
      checkpoint hostile & " -> " & outcome.error
      check not outcome.ok
      check "guard refused" in outcome.error
      # Rolled back whole: not even the legitimate create survived.
      check objects() == before
      check not fileExists(planted)

  test "the schema table is not writable, by SQLite's own refusal":
    # The guard admits writes to the schema rows only because SQLite's own
    # DDL makes them; a statement writing them directly is refused by
    # SQLite itself (`writable_schema` is off, and the guard refuses the
    # pragma that would turn it on). Pinned so that admitting those rows in
    # the guard can never become a way to rewrite the schema.
    let before = objects()
    let create = composeSteps("ladder_probe", fullLadder(), 0, 1)[0]
    let outcome = runGuardedDeclaration(path, "begin immediate;",
      create & "\nupdate sqlite_master set sql = 'x' where name = " &
        "'executions';",
      "commit;", "ext_ladder_probe")
    checkpoint outcome.error
    check not outcome.ok
    check objects() == before

  test "the expression check knows the composer's own parentheses":
    let composed = composeSteps("ladder_probe", fullLadder(), 0, 2).join("\n")
    check expressionRefusal(composed, "ext_ladder_probe") == ""
    check expressionRefusal("alter table t add column x text default " &
      "(abs(1));", "t") != ""
    check expressionRefusal("alter table t add column x text default " &
      "'a(b';", "t") == ""
    check expressionRefusal("create table t (x text check (x in " &
      "((select 1))));", "t") != ""

suite "the data form on the wire":
  # The decoder refuses what this minor does not define rather than reading
  # around it: a flag a daemon ignored would be a rule it silently dropped.
  proc header(w: var BinaryWriter; steps: uint32) =
    w.writeU64(7'u64)
    w.writeString("ladder_probe")
    w.writeString("owner")
    w.writeU32(1'u32)
    w.writeU32(steps)

  proc column(w: var BinaryWriter; flags = 0'u8; typ = 1'u8) =
    w.writeString("label")
    w.writeU8(typ)
    w.writeU8(flags)
    w.writeU32(0'u32)

  proc decodes(payload: string): bool =
    var msg: DeclareExtensionMessage
    decodeDeclareExtension(payload, msg, declarative = true)

  test "a well-formed ladder round-trips":
    let msg = DeclareExtensionMessage(sessionId: sessionId(7'u64),
      extensionId: "ladder_probe", owner: "owner", schemaVersion: 2,
      declarative: true, steps: fullLadder())
    var back: DeclareExtensionMessage
    check decodeDeclareExtension(encodeDeclareExtension(msg), back,
      declarative = true)
    check back.steps == msg.steps
    check back.extensionId == msg.extensionId
    # The control for the cases below: the hand-built frame they bend.
    var w = writer()
    w.header(1)
    w.writeU32(1'u32)
    w.writeU8(1'u8)
    w.writeU32(1'u32)
    w.column()
    check decodes(w.data)

  test "trailing bytes, unknown flags and kinds, and counts past a bound are refused":
    block:
      var w = writer()
      w.header(1); w.writeU32(1'u32); w.writeU8(1'u8); w.writeU32(1'u32)
      w.column()
      check not decodes(w.data & "x")
    block:
      var w = writer()
      w.header(1); w.writeU32(1'u32); w.writeU8(1'u8); w.writeU32(1'u32)
      w.column(flags = 8'u8)
      check not decodes(w.data)
    block:
      var w = writer()
      w.header(1); w.writeU32(1'u32); w.writeU8(1'u8); w.writeU32(1'u32)
      w.column(typ = 5'u8)
      check not decodes(w.data)
    for kind in [0'u8, 4'u8]:
      var w = writer()
      w.header(1); w.writeU32(1'u32); w.writeU8(kind); w.writeU32(1'u32)
      w.column()
      check not decodes(w.data)
    block:
      var w = writer()
      w.header(65)
      check not decodes(w.data)
    block:
      var w = writer()
      w.header(1); w.writeU32(65'u32)
      check not decodes(w.data)
    block:
      var w = writer()
      w.header(1); w.writeU32(1'u32); w.writeU8(1'u8); w.writeU32(257'u32)
      check not decodes(w.data)

  test "the SQL form is never read as data":
    let sql = DeclareExtensionMessage(sessionId: sessionId(3'u64),
      extensionId: "probe", owner: "o", schemaVersion: 1,
      migrations: @["create table ext_probe (x integer);"])
    let sqlBytes = encodeDeclareExtension(sql)
    var decoded: DeclareExtensionMessage
    check decodeDeclareExtension(sqlBytes, decoded, declarative = false)
    check decoded.migrations == sql.migrations
    check not decoded.declarative
    check not decodeDeclareExtension(sqlBytes, decoded, declarative = true)

suite "the ladder's one byte form":
  # The wire and the store's registry share one form, so a ladder declared
  # over the socket is recorded, and its digest taken, over the same bytes.
  test "it round-trips, and is the wire frame's tail":
    let steps = fullLadder()
    var back: seq[LadderStep]
    check decodeLadder(encodeLadder(steps), back)
    check back == steps
    let frame = encodeDeclareExtension(DeclareExtensionMessage(
      sessionId: sessionId(7'u64), extensionId: "ladder_probe", owner: "owner",
      schemaVersion: 2, declarative: true, steps: steps))
    check frame.endsWith(encodeLadder(steps))

  test "it is a function of the steps":
    # Built twice, encoded alike; one mark changed, encoded differently.
    check encodeLadder(fullLadder()) == encodeLadder(fullLadder())
    var unmarked = fullLadder()
    unmarked[0][0].columns[0].releasable = false
    check encodeLadder(unmarked) != encodeLadder(fullLadder())
    check encodeLadder(fullLadder()[0 .. 0]) != encodeLadder(fullLadder())

  test "a refusal leaves the position and the steps alone":
    let bytes = encodeLadder(fullLadder())
    var steps = @[@[createIndex("kept", ["suite"])]]
    var pos = 0
    check not decodeLadder(bytes[0 ..< bytes.len - 1], pos, steps)
    check pos == 0
    check steps == @[@[createIndex("kept", ["suite"])]]
    check not decodeLadder(bytes & "x", steps)
    check steps == @[@[createIndex("kept", ["suite"])]]
    # The control: the whole form, read at an offset, advances past it.
    let framed = "abc" & bytes & "def"
    pos = 3
    check decodeLadder(framed, pos, steps)
    check pos == 3 + bytes.len
    check steps == fullLadder()

  test "a name past its bound is refused, though every byte of it is there":
    # The whole over-long name is present, so only the bound refuses it.
    let overLong = encodeLadder(@[@[createTable([
      ladderColumn(repeat('a', MaxLadderIdentifier + 1), lctText)])]])
    var steps: seq[LadderStep]
    check not decodeLadder(overLong, steps)
    # The control: a name at the bound decodes.
    let atBound = encodeLadder(@[@[createTable([
      ladderColumn(repeat('a', MaxLadderIdentifier), lctText)])]])
    check decodeLadder(atBound, steps)

  test "the bytes are the wire form, pinned":
    # Spelled out byte by byte, so the form cannot drift with its encoder:
    # one step; one operation, kind 1 (create the table) with two columns.
    # Column "a": text, flags 5 (required, releasable), no allowed values.
    # Column "b": integer, flags 2 (has a default), the default an integer
    # value -1 (kind 2, empty text, the u64 integer, zero real bits), and
    # one allowed value, the text "x" (kind 1).
    let steps = @[@[createTable([
      ladderColumn("a", lctText, required = true, releasable = true),
      ladderColumn("b", lctInteger).withDefault(ladderInt(-1)).withAllowed(
        [ladderText("x")])])]]
    let expected =
      "01000000" & "01000000" & "01" & "02000000" &
      "01000000" & "61" & "01" & "05" & "00000000" &
      "01000000" & "62" & "02" & "02" &
        "02" & "00000000" & "ffffffffffffffff" & "0000000000000000" &
        "01000000" &
        "01" & "01000000" & "78" & "0000000000000000" & "0000000000000000"
    check encodeLadder(steps).toHex.toLowerAscii == expected
    var back: seq[LadderStep]
    check decodeLadder(parseHexStr(expected), back)
    check back == steps

suite "releasing a column":
  # A RELEASE (operation kind 4, protocol minor `LadderReleaseMinor`) is the
  # owner's mark, in a later step, that a column an earlier step declared is
  # releasable from that version on. It composes no DDL: the table and the
  # rows it holds stay as they are, and the mark lives in the ladder.
  #
  # Mutations each case is known to fail under: `releasableColumns`
  # ignoring releases; `stepsRefusal` accepting a release of a column no
  # earlier step declares, of a key column, or of one already releasable;
  # the composer writing a statement for a release; the decoder reading
  # kind 4 from the form before `LadderReleaseMinor`.
  proc unmarked(): LadderStep =
    @[createTable([ladderColumn("suite", lctText),
      ladderColumn("test_id", lctText), ladderColumn("error_message", lctText)])]

  test "a later step releases an earlier column, composing no DDL":
    let steps = @[unmarked(),
      @[releaseColumn("suite"), releaseColumn("test_id")]]
    check ladderRefusal("ladder_probe", steps, 2) == ""
    check releasableColumns(steps, 1).len == 0
    check releasableColumns(steps, 2) == @["suite", "test_id"]
    check hasReleases(steps, 2)
    check not hasReleases(steps, 1)
    let composed = composeSteps("ladder_probe", steps, 0, 2)
    check composed.len == 2
    check composed[1] == ""
    check composeSteps("ladder_probe", steps, 1, 2) == @[""]
    # The table's columns are the ones step 0 made; a release adds none.
    check ladderColumnNames(steps, 2) == ladderColumnNames(steps, 1)
    # A release beside other operations composes only theirs.
    let mixed = @[unmarked(),
      @[addColumn(ladderColumn("attempt", lctInteger)),
        releaseColumn("suite"), createIndex("by_suite", ["suite"])]]
    check ladderRefusal("ladder_probe", mixed, 2) == ""
    check composeSteps("ladder_probe", mixed, 1, 2) == @[
      "alter table ext_ladder_probe add column attempt integer;\n" &
      "create index ext_ladder_probe__by_suite on ext_ladder_probe (suite);"]
    check releasableColumns(mixed, 2) == @["suite"]
    # An added column released in a still later step.
    let later = @[unmarked(), @[addColumn(ladderColumn("lane", lctText))],
      @[releaseColumn("lane")]]
    check ladderRefusal("ladder_probe", later, 3) == ""
    check releasableColumns(later, 3) == @["lane"]

  test "each release rule refuses, naming what broke it":
    template refused(steps: seq[LadderStep]; upTo: int; needle: string) =
      let why = ladderRefusal("ok", steps, upTo)
      checkpoint why
      check needle in why
    # No such column in any earlier step.
    refused(@[unmarked(), @[releaseColumn("missing")]], 2,
      "no earlier step declares")
    # Declared by the same step: it is marked where it is declared.
    refused(@[unmarked(), @[addColumn(ladderColumn("lane", lctText)),
      releaseColumn("lane")]], 2, "no earlier step declares")
    # Step 0 has no earlier step, and must begin with the create.
    refused(@[@[releaseColumn("suite")]], 1, "must begin by creating")
    refused(@[unmarked() & @[releaseColumn("suite")]], 1,
      "no earlier step declares")
    # A key column.
    refused(@[unmarked(), @[releaseColumn("host_id")]], 2, "key column")
    refused(@[unmarked(), @[releaseColumn("execution_id")]], 2, "key column")
    # Already releasable: marked where declared, released before, or twice
    # in one step.
    refused(@[@[createTable([ladderColumn("suite", lctText,
      releasable = true)])], @[releaseColumn("suite")]], 2,
      "already releasable")
    refused(@[unmarked(), @[releaseColumn("suite")],
      @[releaseColumn("suite")]], 3, "already releasable")
    refused(@[unmarked(), @[releaseColumn("suite"), releaseColumn("suite")]],
      2, "already releasable")
    # A name that is not an identifier.
    refused(@[unmarked(), @[releaseColumn("Suite")]], 2,
      "no earlier step declares")
    # The control: a step past the declared version is not checked.
    check ladderRefusal("ok", @[unmarked(), @[releaseColumn("missing")]],
      1) == ""

  test "the bytes are the wire form, pinned":
    # Kind 4, then the column's name as a string.
    let steps = @[@[createTable([ladderColumn("a", lctText)])],
      @[releaseColumn("a")]]
    let expected =
      "02000000" &
      "01000000" & "01" & "01000000" &
        "01000000" & "61" & "01" & "00" & "00000000" &
      "01000000" & "04" & "01000000" & "61"
    check encodeLadder(steps).toHex.toLowerAscii == expected
    var back: seq[LadderStep]
    check decodeLadder(parseHexStr(expected), back)
    check back == steps
    check back != @[steps[0], @[releaseColumn("b")]]
    # The form before `LadderReleaseMinor` does not define kind 4.
    var pos = 0
    var before: seq[LadderStep]
    check not decodeLadder(parseHexStr(expected), pos, before,
      releases = false)
    check pos == 0
    # The control: the same reader takes a ladder without a release.
    check decodeLadder(encodeLadder(steps[0 .. 0]), pos, before,
      releases = false)

  test "the protocol reads a release only from a client at its minor":
    check LadderReleaseMinor == FleetConsentMinor + 1'u16
    check RqspProtocolMinor >= LadderReleaseMinor
    let steps = @[@[createTable([ladderColumn("a", lctText)])],
      @[releaseColumn("a")]]
    let frame = encodeDeclareExtension(DeclareExtensionMessage(
      sessionId: sessionId(7'u64), extensionId: "ladder_probe",
      owner: "owner", schemaVersion: 2, declarative: true, steps: steps))
    var decoded: DeclareExtensionMessage
    check not decodeDeclareExtension(frame, decoded, declarative = true)
    check decodeDeclareExtension(frame, decoded, declarative = true,
      releases = true)
    check decoded.steps == steps
