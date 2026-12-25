## A sizing answer reads only runs that started at or before its snapshot.
##
## WHY. The daemon answers `QuerySizing` outside its lock: it takes the set
## of open runs under the lock, then reads the store without it. A session
## that registers between the two, and whose run row the writer drains in
## between, is open, but the set does not name it. Read, it would replay as a
## finished run with only its first executions. `SizingQuery.untilUnixMillis`
## is the snapshot's time, and a run that started after it is not read (a
## run is dated from its session's registration).
##
## FALSIFYING MUTATION (applied by hand and seen to fail): dropping the
## `untilUnixMillis` predicate from `runPredicate` reads the later run, and
## the first case fails.

import std/[options, os, sets, times, unittest]

import runquota_observation_store

proc scratchDir(name: string): string =
  result = getTempDir() / ("runquota-szuntil-" & name & "-" &
    $getCurrentProcessId() & "-" & $epochTime())
  removeDir(result)
  createDir(result)

proc run(id: string; started: int64): RunRow =
  RunRow(runId: id, hostId: "h", tool: "synthetic", toolVersion: "1",
    invocationKind: "build", startedAtUnixMillis: started,
    captureCompleteness: ccComplete, project: some("p"),
    entryPoint: some("build"))

proc execution(runId: string; started: int64): ExecutionRow =
  ExecutionRow(executionId: runId & "-e", hostId: "h", runId: runId,
    commandStatsId: "k", startedAtUnixMillis: started,
    finishedAtUnixMillis: started + 1000, durationMillis: 1000,
    termination: tExited, attempt: 1, peakRssBytes: 1024,
    captureCompleteness: ccComplete, requestedAtUnixMillis: some(started),
    cpuGrantedMilli: some(1000'i64))

suite "sizing_reads_only_runs_before_its_snapshot":
  let dir = scratchDir("until")
  let store = openObservationStore(dir / "observations.sqlite3")
  doAssert store.status == ssOpen, store.lastError
  # The rows reference their host (a foreign key); the hardware identity is
  # left out, since this test reads every profile.
  doAssert store.ensureHostRow("h", "boot-0"), store.lastError
  doAssert store.appendBatch([run("before", 10_000), run("after", 20_000)],
    [execution("before", 10_100), execution("after", 20_100)]),
    store.lastError

  proc idsUntil(until: int64): HashSet[string] =
    for r in store.readSizingRuns(SizingQuery(project: "p",
        sinceUnixMillis: 0, allUsers: true, allProfiles: true,
        untilUnixMillis: until)).runs:
      result.incl(r.runId)

  test "a run that started after the snapshot is not read":
    check idsUntil(15_000) == toHashSet(["before"])

  test "a run that started at the snapshot's instant is read":
    check idsUntil(20_000) == toHashSet(["before", "after"])

  test "control: no snapshot time reads every run":
    check idsUntil(0) == toHashSet(["before", "after"])

  # The pool keeps the store file open between calls, and Windows, unlike
  # POSIX, refuses to delete an open file.
  closePooledConnections()
  removeDir(dir)
