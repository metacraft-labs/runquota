## A later version of an extension may RELEASE a column an earlier version
## declared (docs/database.md, "Extension declarations are data"): the
## table and the rows it already holds stay as they are, the registry's
## recorded ladder carries the mark, and the fleet's `ci` policy keeps that
## column's text from then on while an unreleased column is still redacted.
##
## WHY. A column could be marked releasable only where it was declared, and
## a recorded version's steps cannot be rewritten (`refused-ladder-conflict`).
## An extension declared without marks (codetracer's `ext_codetracer_test`
## and `ext_test_execution` v1 on the host) had no way to mark them short of
## a new table, which would leave its stored rows behind.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * v1 (no marks) with a row, then v2 = v1 and a step releasing `suite` and
##   `test_id`, is `migrated`; the row survives unchanged, the table's
##   columns are the same, and the registry reports both columns
##   releasable. Mutation: `releasableColumns` ignoring releases.
## * Under `ci` the released columns of the v1 row are kept and
##   `error_message` is a token; the control, the same store at v1, keeps
##   none of them. Mutation: the same.
## * `default` still redacts a released column. Mutation: `default`
##   honouring the mark.
## * A v2 that releases a column no earlier step declares, or a key column,
##   is `refused-format` and the registry stays at v1 with its ladder.
##   Mutation: drop the release rules from `stepsRefusal`.
##
## NO MOCKS: real SQLite files built by the store's own code and redacted by
## the same pass the fleet export uses.

import std/[options, os, strutils, tempfiles, unittest]

import runquota_observation_store

const
  Host = "host-release"
  ExtId = "release_probe"
  ServiceUid = 1001'i64

proc v1Step(): LadderStep =
  @[createTable([
    ladderColumn("suite", lctText),
    ladderColumn("test_id", lctText),
    ladderColumn("error_message", lctText),
    ladderColumn("wall_millis", lctInteger)])]

proc declaration(steps: seq[LadderStep]): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: ExtId, owner: "runquota-release-test",
    schemaVersion: int64(steps.len), steps: steps)

proc v1(): ExtensionDeclaration = declaration(@[v1Step()])

proc v2(): ExtensionDeclaration =
  declaration(@[v1Step(), @[releaseColumn("suite"), releaseColumn("test_id")]])

proc scalar(path, sql: string): string =
  let outcome = runSqlite(path, sql)
  doAssert outcome.ok, sql & ": " & outcome.error
  outcome.output.strip()

proc isToken(value: string): bool =
  value.startsWith(redactionTokenPrefix)

proc buildV1Store(path: string) =
  ## A store whose extension is at v1, with one row written under it.
  let store = openObservationStore(path)
  doAssert store.captureEnabled, store.report
  doAssert store.insertHost(HostRow(hostId: Host, createdAtUnixMillis: 1,
    lastBootId: "boot"))
  let hw = store.ensureHostHardware(Host, HardwareProfile(cpuModel: "cpu",
    physicalCores: 2, logicalCores: 4, ramBytes: 8'i64 shl 30, swapBytes: 0,
    diskClass: dcNvme, fsType: "ext4", arch: "x86_64", os: "linux",
    osVersion: "6", kernelVersion: "6.1", virtualization: "bare-metal",
    cpuShareGroup: "local"))
  doAssert store.recordUser(ServiceUid, pkUid, $ServiceUid,
    some("github-runner"))
  doAssert store.insertRun(RunRow(runId: "run", hostId: Host, tool: "t",
    toolVersion: "1", invocationKind: "test", startedAtUnixMillis: 1,
    captureCompleteness: ccComplete, ownerUid: some(ServiceUid)))
  doAssert store.insertExecution(ExecutionRow(executionId: "exec",
    hostId: Host, hardwareId: some(hw), runId: "run", commandStatsId: "key",
    startedAtUnixMillis: 1, finishedAtUnixMillis: 2, durationMillis: 1,
    termination: tExited, attempt: 1, peakRssBytes: 1, maxProcesses: 1,
    captureCompleteness: ccComplete, ownerUid: some(ServiceUid)))
  doAssert store.declareExtension(v1()) == eoCreated
  doAssert store.insertExtensionRow(v1(), ExtensionRow(hostId: Host,
    executionId: "exec",
    columns: @["suite", "test_id", "error_message", "wall_millis"],
    values: @[extText("unit-suite"), extText("test-42"),
              extText("boom in /home/secret/build.log"), extInt(7)])) ==
    ewWritten

proc redactedCopy(source, copy: string; policy: RedactionPolicy) =
  closePooledConnections()
  copyFile(source, copy)
  let report = redactArtifactInPlace(copy, policy, [],
    classOwners = [ServiceUid])
  checkpoint report.detail
  doAssert report.outcome == xoExported, report.detail

let table = extensionTableName(ExtId)

suite "a later version releases a column":
  test "v1 rows survive a v2 that releases columns, and ci keeps them":
    let dir = createTempDir("rq_release_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let source = dir / "local.sqlite"
    buildV1Store(source)
    # The control: at v1 nothing is releasable, and ci keeps none of it.
    redactedCopy(source, dir / "v1-ci.sqlite", rpCi)
    for column in ["suite", "test_id", "error_message"]:
      check scalar(dir / "v1-ci.sqlite", "select " & column & " from " &
        table & ";").isToken
    let columnsBefore = scalar(source, "select group_concat(name, ',') " &
      "from pragma_table_info('" & table & "');")

    let store = openObservationStore(source)
    check store.declareExtension(v2()) == eoMigrated
    # Up to date at v2, and an older client is still accepted.
    check store.declareExtension(v2()) == eoUpToDate
    check store.declareExtension(v1()) == eoAcceptedOlder
    let entry = store.extensionRegistryEntry(ExtId)
    check entry.isSome
    if entry.isSome:
      check entry.get.schemaVersion == 2
      check releasableColumns(entry.get) == @["suite", "test_id"]
      check entry.get.ladder == encodeLadder(v2().steps)
    # The table and its row are as they were.
    check scalar(source, "select group_concat(name, ',') from " &
      "pragma_table_info('" & table & "');") == columnsBefore
    check scalar(source, "select suite || '|' || test_id || '|' || " &
      "error_message || '|' || wall_millis from " & table & ";") ==
      "unit-suite|test-42|boom in /home/secret/build.log|7"

    redactedCopy(source, dir / "v2-ci.sqlite", rpCi)
    let ci = dir / "v2-ci.sqlite"
    check scalar(ci, "select suite from " & table & ";") == "unit-suite"
    check scalar(ci, "select test_id from " & table & ";") == "test-42"
    check scalar(ci, "select error_message from " & table & ";").isToken
    check scalar(ci, "select wall_millis from " & table & ";") == "7"
    # `default` still redacts a released column.
    redactedCopy(source, dir / "v2-default.sqlite", rpDefault)
    for column in ["suite", "test_id", "error_message"]:
      check scalar(dir / "v2-default.sqlite", "select " & column & " from " &
        table & ";").isToken

  test "a release that breaks a rule is refused and changes nothing":
    let dir = createTempDir("rq_release_bad_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let source = dir / "local.sqlite"
    buildV1Store(source)
    let store = openObservationStore(source)
    for bad in [releaseColumn("missing"), releaseColumn("host_id")]:
      check store.declareExtension(declaration(@[v1Step(), @[bad]])) ==
        eoRefusedFormat
    let entry = store.extensionRegistryEntry(ExtId)
    check entry.isSome
    if entry.isSome:
      check entry.get.schemaVersion == 1
      check entry.get.ladder == encodeLadder(v1().steps)
      check releasableColumns(entry.get).len == 0
