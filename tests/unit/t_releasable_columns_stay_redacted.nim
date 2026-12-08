## An extension column marked RELEASABLE is still redacted by every export
## policy that exists today, `default` and `strict` alike, and the marking
## survives the export in the registry's recorded ladder
## (docs/database.md, "Export and redaction").
##
## WHY. `releasable` is the owning product's statement that a column holds
## no path, branch name or command shape (a suite name, a test id). Only
## a policy written to honour that statement may keep such a column; the
## general policies replace every non-key extension text wholesale, because
## RunQuota cannot read an extension's columns and so cannot judge them.
## A marking that silently weakened `default` would let any extension
## declare its way out of redaction.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Under `default` and `strict`, the two marked columns and the unmarked
##   one are all `extension` tokens; the integer column is kept. Mutation:
##   the redaction skipping a column the registry marks releasable.
## * The exported store's registry still reports the two columns as
##   releasable, so a reader of the export (or a later policy) can see the
##   product's statement. Mutation: the export dropping the recorded ladder.
##
## NO MOCKS: real SQLite files written and exported by the store's own code.

import std/[options, os, strutils, tempfiles, unittest]

import runquota_observation_store

const
  Host = "host-releasable"
  ExtId = "releasable_probe"

proc declaration(): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: ExtId, owner: "runquota-releasable-test",
    schemaVersion: 1, steps: @[@[createTable([
      ladderColumn("suite", lctText, releasable = true),
      ladderColumn("test_id", lctText, releasable = true),
      ladderColumn("error_message", lctText),
      ladderColumn("wall_millis", lctInteger)])]])

proc scalar(path, sql: string): string =
  let outcome = runSqlite(path, sql)
  doAssert outcome.ok, sql & ": " & outcome.error
  outcome.output.strip()

proc buildStore(path: string) =
  let store = openObservationStore(path)
  doAssert store.captureEnabled, store.report
  doAssert store.insertHost(HostRow(hostId: Host, createdAtUnixMillis: 1,
    lastBootId: "boot"))
  let hw = store.ensureHostHardware(Host, HardwareProfile(cpuModel: "cpu",
    physicalCores: 2, logicalCores: 4, ramBytes: 8'i64 shl 30, swapBytes: 0,
    diskClass: dcNvme, fsType: "ext4", arch: "x86_64", os: "linux",
    osVersion: "6", kernelVersion: "6.1", virtualization: "bare-metal",
    cpuShareGroup: "local"))
  doAssert store.insertRun(RunRow(runId: "run", hostId: Host, tool: "t",
    toolVersion: "1", invocationKind: "test", startedAtUnixMillis: 1,
    captureCompleteness: ccComplete))
  doAssert store.insertExecution(ExecutionRow(executionId: "exec",
    hostId: Host, hardwareId: some(hw), runId: "run", commandStatsId: "key",
    startedAtUnixMillis: 1, finishedAtUnixMillis: 2, durationMillis: 1,
    termination: tExited, attempt: 1, peakRssBytes: 1, maxProcesses: 1,
    captureCompleteness: ccComplete))
  doAssert store.declareExtension(declaration()) == eoCreated
  doAssert store.insertExtensionRow(declaration(), ExtensionRow(hostId: Host,
    executionId: "exec",
    columns: @["suite", "test_id", "error_message", "wall_millis"],
    values: @[extText("unit-suite"), extText("test-42"),
              extText("boom in /home/secret/build.log"), extInt(7)])) ==
    ewWritten

suite "releasable extension columns":
  test "default and strict still redact them, and the marking survives":
    let dir = createTempDir("rq_releasable_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let source = dir / "local.sqlite"
    buildStore(source)
    let table = extensionTableName(ExtId)
    # Anti-vacuity: the source holds the values in the clear, so a token
    # in the export is the export's doing.
    check scalar(source, "select suite || '|' || test_id from " & table &
      ";") == "unit-suite|test-42"
    for policy in [rpDefault, rpStrict]:
      let copy = dir / ($policy & ".sqlite")
      let report = exportObservationStore(source, copy, policy)
      check report.outcome == xoExported
      checkpoint report.detail
      for column in ["suite", "test_id", "error_message"]:
        check scalar(copy, "select " & column & " from " & table & ";").
          startsWith("[redacted:extension:")
      check scalar(copy, "select wall_millis from " & table & ";") == "7"
      let bytes = readFile(copy)
      for secret in ["unit-suite", "test-42", "/home/secret"]:
        check secret notin bytes
    # The product's statement travels with the export, for a reader or a
    # policy that honours it.
    let exported = openObservationStore(dir / ($rpDefault & ".sqlite"))
    let entry = exported.extensionRegistryEntry(ExtId)
    check entry.isSome
    if entry.isSome:
      check releasableColumns(entry.get) == @["suite", "test_id"]
