## The fleet hub reads an artifact a host shipped only after checking it:
## its size, that it is a sound database, a format version it reads, exactly
## the schema of that version, and a fleet manifest (`checkArtifact`).
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER (the
## MS-2 shape: with a check removed, the artifact it exists for is accepted).
##
## * A genuine artifact, written by the host library's own export, is
##   accepted, with its version and manifest read back. THE POSITIVE
##   CONTROL for every refusal below: each starts from a copy of it.
## * An extra table, a view, a trigger, or an extra index on a spine table
##   is refused (`refused-schema`). Mutation: the allow-list check dropped.
## * A spine table whose definition differs (a column added) is refused.
##   Mutation: comparing names only, not the definitions.
## * A table the version's artifact has, dropped, is refused. Mutation: the
##   missing-row check dropped.
## * A plain `ext_*` table is accepted and named; an `ext_*` VIEW is not,
##   nor one with a generated column, whose expression would run when the
##   hub reads it. Mutation: the generated-column check dropped.
## * A schema version the hub does not read is refused
##   (`refused-unknown-format`); a file that is not a database
##   (`refused-malformed`); a manifest that is not a fleet artifact's
##   (`refused-manifest`); a file over the size limit (`refused-too-large`,
##   checked with a sparse file).
##
## NO MOCKS: the host library writes the artifact; real SQLite files.

import std/[options, os, tempfiles, unittest]

import runquota_observation_store
import runquota_fleet_hub/artifact

const Host = "host-reader"

proc genuineArtifact(dir: string): string =
  ## A real fleet artifact: a store, one run and one execution of a service
  ## account, exported.
  let store = openObservationStore(dir / "store.sqlite")
  doAssert store.captureEnabled, store.report
  doAssert store.ensureHostRow(Host, "boot")
  let hw = store.ensureHostHardware(Host, HardwareProfile(cpuModel: "cpu",
    physicalCores: 2, logicalCores: 4, ramBytes: 8'i64 shl 30, swapBytes: 0,
    diskClass: dcNvme, fsType: "ext4", arch: "x86_64", os: "linux",
    osVersion: "6", kernelVersion: "6.1", virtualization: "bare-metal",
    cpuShareGroup: "local"))
  doAssert store.recordUser(2001, pkUid, "2001", some("ci-runner"), 1)
  doAssert store.setJournalHost(Host)
  doAssert appendStatementsAt(store.path, [
    runInsertStatement(RunRow(runId: "r", hostId: Host, tool: "t",
      toolVersion: "1", invocationKind: "test", startedAtUnixMillis: 10,
      captureCompleteness: ccComplete, ownerUid: some(2001'i64))),
    executionInsertStatement(ExecutionRow(executionId: "e", hostId: Host,
      hardwareId: some(hw), runId: "r", commandStatsId: "k",
      startedAtUnixMillis: 10, finishedAtUnixMillis: 20, durationMillis: 10,
      termination: tExited, attempt: 1, peakRssBytes: 1, maxProcesses: 1,
      captureCompleteness: ccComplete, ownerUid: some(2001'i64)))]).ok
  let exported = store.exportSince(FleetOwners(shareOwners: @["2001"]), 0,
    dir / "spool", 100)
  doAssert exported.ok, exported.detail
  doAssert exported.artifacts.len == 1
  closePooledConnections()
  exported.artifacts[0].path

suite "the hub's reading of an artifact":
  var dir = ""
  var genuine = ""
  setup:
    dir = createTempDir("rq_hub_reader_", "")
    genuine = genuineArtifact(dir)
  teardown:
    closePooledConnections()
    removeDir(dir)

  proc variant(name, sql: string): string =
    result = dir / (name & ".sqlite")
    copyFile(genuine, result)
    let r = runSqlite(result, sql)
    doAssert r.ok, name & ": " & r.error
    closePooledConnections()

  test "a genuine artifact is accepted (the positive control)":
    let c = checkArtifact(genuine)
    checkpoint c.detail
    check c.refusal == arAccepted
    check c.version == spineSchemaVersion
    check c.manifestValue("artifact.format") == fleetArtifactFormat
    check c.extensionTables.len == 0

  test "anything the version's artifact does not have is refused":
    for (name, sql) in [
        ("extra-table", "create table smuggled (x text);"),
        ("view", "create view v as select 1;"),
        ("trigger", "create trigger tr after insert on runs begin " &
          "select 1; end;"),
        ("index", "create index idx_runs_tool on runs (tool);"),
        ("ext-view", "create view ext_probe as select 1;"),
        ("ext-generated", "create table ext_gen (host_id text, " &
          "execution_id text, g text as (upper(host_id)));"),
        ("ext-generated-stored", "create table ext_gen (host_id text, " &
          "execution_id text, g text as (upper(host_id)) stored);")]:
      let c = checkArtifact(variant(name, sql))
      checkpoint name & ": " & c.detail
      check c.refusal == arSchema

  test "a changed or missing spine table is refused":
    check checkArtifact(variant("altered",
      "alter table runs add column smuggled text;")).refusal == arSchema
    check checkArtifact(variant("missing",
      "drop table projects;")).refusal == arSchema

  test "a plain extension table is accepted and named":
    let c = checkArtifact(variant("ext",
      "create table ext_probe (host_id text not null, execution_id text " &
      "not null, note text, primary key (host_id, execution_id));"))
    checkpoint c.detail
    check c.refusal == arAccepted
    check c.extensionTables == @["ext_probe"]

  test "the wrong version, a non-database, a non-fleet manifest, a giant":
    check checkArtifact(variant("old", "pragma user_version = 13;")).
      refusal == arUnknownFormat
    check checkArtifact(variant("new", "pragma user_version = " &
      $(spineSchemaVersion + 1) & ";")).refusal == arUnknownFormat
    writeFile(dir / "junk.sqlite", "not a database, not even close")
    check checkArtifact(dir / "junk.sqlite").refusal == arMalformed
    check checkArtifact(variant("manifest", "update " & exportManifestTable &
      " set value = 'something-else' where key = 'artifact.format';")).
      refusal == arManifest
    let giant = dir / "giant.sqlite"
    var f = open(giant, fmWrite)
    f.setFilePos(maxArtifactBytes + 1)
    f.write("x")
    f.close()
    check checkArtifact(giant).refusal == arTooLarge
