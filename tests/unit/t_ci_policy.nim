## The fleet's `ci` redaction policy (docs/database.md, "Shipping to the
## fleet store"): what it keeps of a service-class artifact, and that it
## redacts everything else exactly as `default` does.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Extension columns the declaration marks `releasable` are kept under
##   `ci` (the path scan still runs on them); an unmarked column is a token.
##   Control: the same rows under a declaration with no marking come out as
##   tokens, so the kept values are the marking's doing. Mutation: `ci`
##   ignoring the marking (every extension text a token).
## * Under `ci` the command id, branch, workspace, project name, entry
##   point, repository remote and task name are kept, and a listed service
##   owner's name is kept while an agent owner's is a token, row by row.
##   Everything else is what `default` makes of it: the path in a kept
##   column is redacted, a SID principal is a token, numbers are kept.
##   Mutations: the owner name kept for every row; the path scan skipped
##   under `ci`.
## * Another owner's run that travels only as an execution's parent (a run
##   can name a different owner from its executions), and a project only
##   such a run names, are redacted as `default` redacts them: `ci` keeps
##   what it keeps for the artifact's own owners only. Mutation: `ci`
##   applied to every row of the copy.
## * The manifest records the policy as `ci`.
##
## NO MOCKS: real SQLite files built by the store's own code and redacted
## by the same pass the fleet export uses.

import std/[options, os, strutils, tempfiles, unittest]

import runquota_observation_store

const
  Host = "host-ci-policy"
  ExtId = "ci_probe"
  ServiceUid = 1001'i64
  AgentUid = 1000'i64
  OtherUid = 1002'i64
    ## A person whose run is the parent of a service execution.

proc declaration(marked: bool): ExtensionDeclaration =
  ExtensionDeclaration(extensionId: ExtId, owner: "runquota-ci-test",
    schemaVersion: 1, steps: @[@[createTable([
      ladderColumn("suite", lctText, releasable = marked),
      ladderColumn("test_id", lctText, releasable = marked),
      ladderColumn("error_message", lctText),
      ladderColumn("wall_millis", lctInteger)])]])

proc scalar(path, sql: string): string =
  let outcome = runSqlite(path, sql)
  doAssert outcome.ok, sql & ": " & outcome.error
  outcome.output.strip()

proc isToken(value: string): bool =
  value.startsWith(redactionTokenPrefix)

proc buildStore(path: string; marked: bool) =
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
  doAssert store.recordUser(AgentUid, pkUid, $AgentUid, some("alice"))
  doAssert store.insertRun(RunRow(runId: "run", hostId: Host, tool: "t",
    toolVersion: "1", invocationKind: "test", startedAtUnixMillis: 1,
    captureCompleteness: ccComplete, ownerUid: some(ServiceUid),
    workspaceId: some("agents-ws at /home/alice/ws-ci"), gitBranch: some(
        "agents"),
    gitCommit: some("0123456789abcdef"), profile: some("release"),
    project: some("reprobuild"), entryPoint: some("ci-tests")))
  doAssert store.insertExecution(ExecutionRow(executionId: "exec",
    hostId: Host, hardwareId: some(hw), runId: "run",
    commandStatsId: "nim-c-repro", startedAtUnixMillis: 1,
    finishedAtUnixMillis: 2, durationMillis: 1, termination: tExited,
    attempt: 1, peakRssBytes: 1, maxProcesses: 1,
    captureCompleteness: ccComplete,
    task: some(TaskIdentity(canonicalRemote: "github.com/o/reprobuild",
      kind: "test", name: "t_build_graph"))))
  # A person's run, with a service account's execution under it.
  doAssert store.recordUser(OtherUid, pkUid, $OtherUid, some("bob"))
  doAssert store.insertRun(RunRow(runId: "foreign", hostId: Host, tool: "t",
    toolVersion: "1", invocationKind: "test", startedAtUnixMillis: 1,
    captureCompleteness: ccComplete, ownerUid: some(OtherUid),
    gitBranch: some("bob-private-branch"), project: some("bob-project"),
    entryPoint: some("bob-entry")))
  doAssert store.insertExecution(ExecutionRow(executionId: "exec-foreign",
    hostId: Host, hardwareId: some(hw), runId: "foreign",
    commandStatsId: "nim-c-repro", startedAtUnixMillis: 1,
    finishedAtUnixMillis: 2, durationMillis: 1, termination: tExited,
    attempt: 1, peakRssBytes: 1, maxProcesses: 1,
    captureCompleteness: ccComplete, ownerUid: some(ServiceUid)))
  doAssert store.declareExtension(declaration(marked)) == eoCreated
  doAssert store.insertExtensionRow(declaration(marked), ExtensionRow(
    hostId: Host, executionId: "exec",
    columns: @["suite", "test_id", "error_message", "wall_millis"],
    values: @[extText("unit-suite /home/secret/suite"), extText("test-42"),
              extText("boom"), extInt(7)])) == ewWritten

proc redacted(dir, name: string; marked: bool; policy: RedactionPolicy;
              keepNames: seq[int64] = @[];
              classOwners: seq[int64] = @[ServiceUid, AgentUid]): string =
  ## A store built as above, redacted in place under `policy` as the fleet
  ## export redacts its artifacts.
  let source = dir / (name & "-source.sqlite")
  buildStore(source, marked)
  closePooledConnections()
  result = dir / (name & ".sqlite")
  copyFile(source, result)
  let report = redactArtifactInPlace(result, policy, [],
    keepOwnerNames = keepNames, classOwners = classOwners)
  checkpoint report.detail
  doAssert report.outcome == xoExported, report.detail

suite "the ci redaction policy":
  test "ci keeps releasable extension columns":
    let dir = createTempDir("rq_ci_rel_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let table = extensionTableName(ExtId)
    let ci = redacted(dir, "ci", marked = true, rpCi)
    # The marked columns are kept, with the path in one of them redacted.
    let suite = scalar(ci, "select suite from " & table & ";")
    check suite.startsWith("unit-suite ")
    check "/home/secret" notin suite
    check scalar(ci, "select test_id from " & table & ";") == "test-42"
    check scalar(ci, "select error_message from " & table & ";").isToken
    check scalar(ci, "select wall_millis from " & table & ";") == "7"
    # The control: no marking, and ci keeps none of them.
    let unmarked = redacted(dir, "unmarked", marked = false, rpCi)
    for column in ["suite", "test_id", "error_message"]:
      check scalar(unmarked, "select " & column & " from " & table & ";").
        isToken

  test "ci redacts what default does, less its exemptions":
    let dir = createTempDir("rq_ci_set_", "")
    defer:
      closePooledConnections()
      removeDir(dir)
    let ci = redacted(dir, "ci", marked = false, rpCi,
      keepNames = @[ServiceUid])
    let default = redacted(dir, "default", marked = false, rpDefault)
    # Kept under ci, a token under default.
    for (sql, clear) in [
        ("select git_branch from runs where run_id = 'run';", "agents"),
        ("select command_stats_id from executions where execution_id = " &
         "'exec';", "nim-c-repro"),
        ("select p.name from projects p join runs r on r.project_id = " &
         "p.project_id where r.run_id = 'run';", "reprobuild"),
        ("select entry_point from runs where run_id = 'run';", "ci-tests"),
        ("select canonical_remote from repositories;",
         "github.com/o/reprobuild"),
        ("select name from tasks;", "t_build_graph")]:
      checkpoint sql
      check scalar(ci, sql) == clear
      check scalar(default, sql).isToken
    # Kept by both.
    for (sql, clear) in [
        ("select git_commit from runs;", "0123456789abcdef"),
        ("select profile from runs;", "release")]:
      checkpoint sql
      check scalar(ci, sql) == clear
      check scalar(default, sql) == clear
    # The workspace is kept as a column, but its path is still redacted.
    let workspace = scalar(ci, "select workspace_id from runs;")
    check workspace.startsWith("agents-ws at ")
    check "/home/alice" notin workspace
    # The other owner's run, a parent only, and its project: redacted as
    # `default` redacts them, though the artifact is `ci`.
    for sql in ["select git_branch from runs where run_id = 'foreign';",
                "select entry_point from runs where run_id = 'foreign';",
                "select p.name from projects p join runs r on r.project_id " &
                "= p.project_id where r.run_id = 'foreign';"]:
      checkpoint sql
      check scalar(ci, sql).isToken
    check "bob-private-branch" notin readFile(ci)
    check "bob-project" notin readFile(ci)
    # Owner names, row by row: the listed service account's is kept, the
    # agent account's is a token.
    check scalar(ci, "select name from users where owner_uid = " &
      $ServiceUid & ";") == "github-runner"
    check scalar(ci, "select name from users where owner_uid = " &
      $AgentUid & ";").isToken
    # Unmarked extension text is a token under both.
    check scalar(ci, "select error_message from " &
      extensionTableName(ExtId) & ";").isToken
    check scalar(ci, "select value from export_manifest where key = " &
      "'policy';") == "ci"
    # Nothing ci did not keep survives in the file's bytes.
    let bytes = readFile(ci)
    for secret in ["/home/alice", "/home/secret", "boom"]:
      check secret notin bytes
