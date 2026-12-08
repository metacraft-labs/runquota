## Real fleet artifacts for the hub tests, written by the host library's own
## export (`exportSince`), so every test reads what a host actually ships.
##
## NOT A MOCK: a real observation store, real rows through the store's
## writers, a real export through the ship journal.

import std/[options, os]

import runquota_observation_store

type
  ArtifactSpec* = object
    host*: string
    runs*: int
      ## Each with two executions, one of them carrying a CPU profile.
    startedAt*: int64
    owner*: int64
    ownerName*: string
      ## A service account's: the artifact is the `ci` consent class's.
    hardware*: HardwareProfile
      ## The host's hardware; `hardware()` when its CPU model is empty.
    firstRun*: int
      ## The first run's number, so two batches of one host name different
      ## runs.
    extension*: ExtensionDeclaration
      ## When its id is set, declared, with one row per execution:
      ## `probe_label` its name, `probe_count` its index in the run.

proc hardware*(): HardwareProfile =
  HardwareProfile(cpuModel: "cpu-model", physicalCores: 4, logicalCores: 8,
    ramBytes: 16'i64 shl 30, swapBytes: 0, diskClass: dcNvme, fsType: "ext4",
    arch: "x86_64", os: "linux", osVersion: "6", kernelVersion: "6.1",
    virtualization: "bare-metal", cpuShareGroup: "local")

proc defaultSpec*(host: string): ArtifactSpec =
  ArtifactSpec(host: host, runs: 2, startedAt: 1_000, owner: 2001,
    ownerName: "ci-runner-1")

proc buildArtifacts*(dir: string; spec: ArtifactSpec): seq[string] =
  ## A store in `dir` holding `spec`'s rows, exported; the artifacts' paths.
  createDir(dir)
  let store = openObservationStore(dir / "store.sqlite")
  doAssert store.captureEnabled, store.report
  doAssert store.ensureHostRow(spec.host, "boot")
  let hw = store.ensureHostHardware(spec.host,
    if spec.hardware.cpuModel.len > 0: spec.hardware else: hardware())
  doAssert store.recordUser(spec.owner, pkUid, $spec.owner,
    some(spec.ownerName), 1)
  doAssert store.setJournalHost(spec.host)
  var statements: seq[string] = @[]
  for r in spec.firstRun ..< spec.firstRun + spec.runs:
    let runId = spec.host & "-run-" & $r
    let at = spec.startedAt + int64(r - spec.firstRun) * 1000
    statements.add(runInsertStatement(RunRow(runId: runId, hostId: spec.host,
      tool: "tool", toolVersion: "1", invocationKind: "test",
      startedAtUnixMillis: at, captureCompleteness: ccComplete,
      project: some("project-" & $r), ownerUid: some(spec.owner))))
    for e in 0 ..< 2:
      var row = ExecutionRow(executionId: runId & "-exec-" & $e,
        hostId: spec.host, hardwareId: some(hw), runId: runId,
        commandStatsId: "key-" & $e, startedAtUnixMillis: at + int64(e),
        finishedAtUnixMillis: at + int64(e) + 100, durationMillis: 100,
        termination: tExited, attempt: 1, peakRssBytes: 1000 + int64(e),
        maxProcesses: 1, captureCompleteness: ccComplete,
        ownerUid: some(spec.owner),
        task: some(TaskIdentity(canonicalRemote: "github.com/o/repo",
          kind: "test", name: "suite/case-" & $e)))
      if e == 0:
        row.cpuProfileIntervalMillis = 1000
        row.cpuProfileSamples = @[100'u16, 200'u16, 0'u16, 65535'u16]
      statements.add(executionInsertStatement(row))
  let written = appendStatementsAt(store.path, statements)
  doAssert written.ok, written.error
  if spec.extension.extensionId.len > 0:
    let declared = store.declareExtension(spec.extension)
    doAssert declared == eoCreated, $declared
    # As the daemon does after a declaration creates a table: its rows are
    # journaled, so the export ships them.
    doAssert store.ensureExtensionJournalTriggers()
    for r in spec.firstRun ..< spec.firstRun + spec.runs:
      for e in 0 ..< 2:
        let id = spec.host & "-run-" & $r & "-exec-" & $e
        doAssert store.insertExtensionRow(spec.extension, ExtensionRow(
          hostId: spec.host, executionId: id,
          columns: @["probe_label", "probe_count"],
          values: @[extText(id), extInt(e)])) == ewWritten
  let exported = store.exportSince(FleetOwners(shareOwners: @[$spec.owner]),
    0, dir / "spool",
    spec.startedAt + 1_000_000)
  doAssert exported.ok, exported.detail
  for artifact in exported.artifacts:
    result.add(artifact.path)
  closePooledConnections()
