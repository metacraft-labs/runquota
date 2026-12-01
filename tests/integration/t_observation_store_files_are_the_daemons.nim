## The observation store's files are the daemon's alone.
##
## `runquotad` is the store's only sanctioned reader; a participant asks over
## the socket, where the answer is scoped to the caller. Under the service's
## umask (`0007`, `nix/modules/runquotad-nixos.nix`) the store used to come
## out `0640` with the admission group, so any participant could read every
## user's rows straight out of the file. What is asserted here, against the
## real `runquotad` started under that umask:
##
## * created_0600. A store the daemon creates, and the `-wal` and `-shm`
##   files SQLite creates beside it, are mode `0600`. Falsifying mutation:
##   not creating the file before SQLite opens it and not narrowing it
##   (`store_files.createStoreFile` / `narrowStoreFiles`) leaves all three
##   `0640` under this umask.
## * narrowed_at_start. A store left `0640` (by an older daemon) is `0600`
##   after the next start, with its rows intact. Mutation: not narrowing an
##   existing store at start leaves it `0640`.
##
## Reading the file as a second uid is the property these modes exist for;
## that needs a second real uid and root, and is the record's own test
## (`t_observation_store_unreadable_by_second_uid`, on a host that has
## them). This file asserts the modes, which decide it.
##
## NO MOCKS: the built `runquotad`, a real store, real file modes.

when defined(posix):
  import std/[os, osproc, posix, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import daemon_endpoint

  const MiB = 1024'u64 * 1024'u64

  proc scratchRoot(name: string): string =
    result = getTempDir() / (name & "-" & $getCurrentProcessId())
    removeDir(result)
    createDir(result)

  proc modeOf(path: string): int =
    var info: Stat
    if stat(path.cstring, info) != 0: return -1
    int(info.st_mode) and 0o777

  proc startDaemon(root, socket: string): Process =
    # THE SERVICE'S UMASK, inherited by the daemon.
    discard umask(Mode(0o007))
    result = startProcess(daemonPath(),
      args = @["--socket", socket,
               "--host-identity-file", root / "host-id",
               "--observation-db", root / "observations.sqlite3",
               "--measurement", "capture=on",
               "--ambient-sample-interval-millis", "0"],
      options = {poStdErrToStdOut})
    discard umask(Mode(0o022))
    for _ in 0 ..< 400:
      if endpointIsBound(socket): break
      sleep(25)

  proc stop(process: Process) =
    if process.running:
      process.terminate()
      discard process.waitForExit(5000)
    if process.running:
      process.kill()
      discard process.waitForExit(5000)
    process.close()

  proc awaitCapture(socket: string): bool =
    ## Capture comes on after the socket is bound, once the store has been
    ## opened and checked; a session opened before that is not recorded.
    putEnv("RUNQUOTA_SOCKET", socket)
    for _ in 0 ..< 600:
      try:
        var client = connectDefault()
        let text = client.inspectionJson("observations")
        client.close()
        if "\"capture_enabled\":true" in text:
          return true
      except CatchableError:
        discard
      sleep(50)

  proc oneLease(socket: string) =
    putEnv("RUNQUOTA_SOCKET", socket)
    var client = connectDefault()
    var session = client.registerSession("store-files", "0.1.0")
    var request = resourceRequest("store-files", milliCpu(1000),
      bytes(64'u64 * MiB))
    request.commandStatsId = "store-files"
    var lease = session.requestLease(request)
    lease.markStarting()
    lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
    lease.finish(outcome = succeeded(), peakMemoryBytes = 1_000_000'u64,
      processCount = 1'u32)
    lease.release()
    session.closeSession()
    client.close()

  suite "observation store files are the daemon's":
    test "created_0600":
      let root = scratchRoot("rq-store-files-new")
      defer: removeDir(root)
      let socket = root / "ep" / "d.sock"
      createDir(root / "ep")
      let db = root / "observations.sqlite3"
      let daemon = startDaemon(root, socket)
      try:
        check awaitCapture(socket)
        oneLease(socket)
        # Wait until the row is committed, which is when -wal exists.
        for _ in 0 ..< 200:
          if fileExists(db & "-wal"): break
          sleep(50)
        for file in [db, db & "-wal", db & "-shm"]:
          checkpoint file
          check fileExists(file)
          check modeOf(file) == 0o600
      finally:
        daemon.stop()
        closePooledConnections()

    test "narrowed_at_start":
      let root = scratchRoot("rq-store-files-old")
      defer: removeDir(root)
      let socket = root / "ep" / "d.sock"
      createDir(root / "ep")
      let db = root / "observations.sqlite3"
      var daemon = startDaemon(root, socket)
      try:
        check awaitCapture(socket)
        oneLease(socket)
      finally:
        daemon.stop()
        closePooledConnections()
      # What an older daemon under this umask left behind.
      check chmod(db.cstring, Mode(0o640)) == 0
      check modeOf(db) == 0o640
      let rowsBefore = openObservationStore(db).readExecutions().len
      closePooledConnections()
      check rowsBefore >= 1
      daemon = startDaemon(root, socket)
      try:
        check awaitCapture(socket)
        check modeOf(db) == 0o600
        oneLease(socket)
      finally:
        daemon.stop()
        closePooledConnections()
      check modeOf(db) == 0o600
      check openObservationStore(db).readExecutions().len == rowsBefore + 1
      closePooledConnections()
else:
  import std/unittest
  suite "observation store files are the daemon's":
    test "created_0600":
      skip()
    test "narrowed_at_start":
      skip()
