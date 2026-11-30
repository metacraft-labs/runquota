## The wire form of `DeclareExtension` at protocol minor 15
## (`ExtensionSchemaMinor`): the ladder as data, and the SQL form a daemon
## at that minor reads only to refuse.
##
## * The data form round trips every operation, column type, flag, default
##   and allowed value. Mutation: dropping a field from the encoder or the
##   decoder fails the equality.
## * The decoder refuses what it must not guess at: an unknown operation
##   kind, an unknown column type, an unknown flag bit, a NULL default, a
##   unique flag other than 0 or 1, step, column, allowed-value and
##   index-column counts over their bounds, and trailing bytes. Each mutated payload is built from a valid one by changing one
##   byte, so the refusal is about that byte. Mutation: accepting any of
##   them (dropping its check) fails its case.
## * The SQL form, the bytes a minor-14 client sends, decodes with
##   `asData = false` and is refused by the data decoder. Which form a
##   daemon reads is decided by the minor the client announced, never by
##   guessing from the bytes.
##
## NO MOCKS: the real codec over real byte strings.

import std/[strutils, unittest]

import runquota_codec
import runquota_core
import runquota_protocol

proc sample(): DeclareExtensionMessage =
  DeclareExtensionMessage(sessionId: sessionId(7), extensionId: "probe",
    owner: "codec-test", schemaVersion: 2, steps: @[
      ExtensionStep(operations: @[
        createTable([
          column("label", ectText, required = true).withDefault(
            textLiteral("it's")),
          column("kind", ectText, allowed = [textLiteral("a"),
            textLiteral("b")]),
          column("count", ectInteger).withDefault(integerLiteral(-3)),
          column("ratio", ectReal, allowed = [realLiteral(0.5),
            integerLiteral(1)]),
          column("data", ectBlob)]),
        createIndex("by_label", ["label", "host_id"], unique = true)]),
      ExtensionStep(operations: @[
        addColumn(column("extra", ectText)),
        createIndex("by_extra", ["extra"])])])

suite "extension_schema_codec":
  test "the minor number":
    check ExtensionSchemaMinor == 15'u16
    check ExtensionSchemaMinor > MemoryCapMinor
    check RqspProtocolMinor >= ExtensionSchemaMinor

  test "the data form round trips":
    let msg = sample()
    var decoded: DeclareExtensionMessage
    check decodeDeclareExtension(encodeDeclareExtension(msg), decoded)
    check decoded.sessionId.value == 7'u64
    check decoded.extensionId == "probe"
    check decoded.owner == "codec-test"
    check decoded.schemaVersion == 2'u32
    check decoded.steps == msg.steps
    check decoded.migrations.len == 0

  test "the data decoder refuses what it must not guess at":
    let good = encodeDeclareExtension(sample())
    var decoded: DeclareExtensionMessage
    check decodeDeclareExtension(good, decoded)
    # The header: u64 session, string id, string owner, u32 version, then
    # u32 step count and u32 operation count; the first operation kind
    # follows. Strings are a u32 length and the bytes.
    let firstKind = 8 + (4 + "probe".len) + (4 + "codec-test".len) + 4 + 4 + 4
    check uint8(good[firstKind]) == 1'u8
    proc mutated(at: int; value: uint8): string =
      result = good
      result[at] = char(value)
    check not decodeDeclareExtension(mutated(firstKind, 0), decoded)
    check not decodeDeclareExtension(mutated(firstKind, 4), decoded)
    # First column: kind, u32 column count, string name, u8 type, u8 flags.
    let firstType = firstKind + 1 + 4 + (4 + "label".len)
    check uint8(good[firstType]) == 1'u8
    check not decodeDeclareExtension(mutated(firstType, 0), decoded)
    check not decodeDeclareExtension(mutated(firstType, 5), decoded)
    check uint8(good[firstType + 1]) == 3'u8
    check not decodeDeclareExtension(mutated(firstType + 1, 7), decoded)
    # The default cell's kind: a NULL is not a value.
    check uint8(good[firstType + 2]) == uint8(ord(extCellText))
    check not decodeDeclareExtension(
      mutated(firstType + 2, uint8(ord(extCellNull))), decoded)
    # Trailing bytes.
    check not decodeDeclareExtension(good & "\0", decoded)
    # Column, allowed-value and index-column counts over their bounds.
    var wide = DeclareExtensionMessage(extensionId: "probe", owner: "o",
      schemaVersion: 1)
    var columns: seq[ExtensionColumnSpec] = @[]
    for i in 0 .. maxExtensionColumnsPerTable:
      columns.add(column("c" & $i, ectText))
    wide.steps = @[ExtensionStep(operations: @[createTable(columns)])]
    check not decodeDeclareExtension(encodeDeclareExtension(wide), decoded)
    var allowed: seq[ExtensionLiteral] = @[]
    for i in 0 .. maxExtensionAllowedValues:
      allowed.add(integerLiteral(i))
    wide.steps = @[ExtensionStep(operations: @[createTable([
      column("c", ectInteger, allowed = allowed)])])]
    check not decodeDeclareExtension(encodeDeclareExtension(wide), decoded)
    var indexColumns: seq[string] = @[]
    for i in 0 .. maxExtensionIndexColumns:
      indexColumns.add("c" & $i)
    wide.steps = @[ExtensionStep(operations: @[createIndex("i",
      indexColumns)])]
    check not decodeDeclareExtension(encodeDeclareExtension(wide), decoded)
    # A step count over the bound.
    var tooMany = DeclareExtensionMessage(extensionId: "probe", owner: "o",
      schemaVersion: 1)
    for _ in 0 .. MaxExtensionMigrations:
      tooMany.steps.add(ExtensionStep())
    check not decodeDeclareExtension(encodeDeclareExtension(tooMany), decoded)

  test "the unique flag is 0 or 1":
    let msg = DeclareExtensionMessage(extensionId: "probe", owner: "o",
      schemaVersion: 1, steps: @[ExtensionStep(operations: @[
        createIndex("by_x", ["x"], unique = true)])])
    let bytes = encodeDeclareExtension(msg)
    let flagAt = bytes.len - (4 + 4 + "x".len) - 1
    check uint8(bytes[flagAt]) == 1'u8
    var decoded: DeclareExtensionMessage
    check decodeDeclareExtension(bytes, decoded)
    var bad = bytes
    bad[flagAt] = char(2)
    check not decodeDeclareExtension(bad, decoded)

  test "the SQL form is never read as data":
    let sql = DeclareExtensionMessage(sessionId: sessionId(3),
      extensionId: "probe", owner: "o", schemaVersion: 1,
      migrations: @["create table ext_probe (x integer);"])
    let sqlBytes = encodeDeclareExtension(sql, asData = false)
    var decoded: DeclareExtensionMessage
    check decodeDeclareExtension(sqlBytes, decoded, asData = false)
    check decoded.migrations == sql.migrations
    check not decodeDeclareExtension(sqlBytes, decoded)
