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
  import private_broker_owner
  import named_host_file
  import std/[os, osproc, posix, strutils, unittest]

  from runquota_ipc import endpointDirectoryPermissions
  import runquota_client
  import runquota_core
  import runquota_observation_store
  import runquota_protocol
  import daemon_binary
  import daemon_endpoint
  import pinned_cpu_pressure

  const MiB = 1024'u64 * 1024'u64

  proc scratchRoot(name: string): string =
    result = getTempDir() / (name & "-" & $getCurrentProcessId())
    removeDir(result)
    createDir(result)

  proc rendezvousDir(root: string;
                     fixturePolicy: var PrivateBrokerCallerPolicyBinding):
      string =
    ## A private endpoint directory the client trusts: the caller's own,
    ## with the fixture's group bound as the private broker policy, so a
    ## host whose configured daemon owner is another uid does not refuse it.
    result = root / "ep"
    createDir(result)
    fixturePolicy = bindPrivateBrokerPolicyToCaller(
      privateEndpointGroup(result))
    setFilePermissions(result, endpointDirectoryPermissions())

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
               "--ambient-sample-interval-millis", "0"] &
             pinnedCpuPressureArgs(root),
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
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("rq-store-files-new")
      defer: removeDir(root)
      var endpointPolicy: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy)
      let socket = rendezvousDir(root, endpointPolicy) / "d.sock"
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
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("rq-store-files-old")
      defer: removeDir(root)
      var endpointPolicy: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy)
      let socket = rendezvousDir(root, endpointPolicy) / "d.sock"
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
elif defined(windows):
  ## WINDOWS: the same two POSIX clauses, plus a third this platform alone
  ## needs. Mode 0600/0640 becomes the projected mode of a protected DACL
  ## (`runquota_ipc/segment_mode`); "the daemon's account" is the SID
  ## `createStoreFile`/`narrowStoreFiles` restrict to, read back the same
  ## way. NO MOCKS: the built `runquotad.exe`, a real store, real DACLs
  ## read and widened with the real Win32 security APIs.
  import std/[os, osproc, strutils, unittest, winlean]

  import runquota_client
  import runquota_core
  import runquota_ipc
  import runquota_observation_store
  import runquota_protocol
  import runquota_daemon/store_files
  import daemon_binary
  import pinned_cpu_pressure
  import windows_daemon_fixture

  const MiB = 1024'u64 * 1024'u64

  proc setFileSecurityW(fileName: WideCString; securityInformation: int32;
                        securityDescriptor: pointer): WINBOOL {.
    stdcall, dynlib: "advapi32.dll", importc: "SetFileSecurityW".}
  proc convertStringSecurityDescriptorToSecurityDescriptorW(
    sddl: WideCString; revision: int32; descriptor: ptr pointer;
    size: ptr int32): WINBOOL {.
    stdcall, dynlib: "advapi32.dll",
    importc: "ConvertStringSecurityDescriptorToSecurityDescriptorW".}

  const
    DaclSecurityInformationFlag = 0x00000004'i32
    # A DACL ONLY (no "O:" clause): widens access without touching the
    # file's owner, the same shape SQLite recreating `-wal`/`-shm` under
    # the directory's inherited DACL would leave (an owner the daemon
    # still recognises, access it should not have granted).
    EveryoneFullAccessSddl = "D:(A;;GA;;;WD)"

  proc widenFileDacl(path: string) =
    ## Simulates "this file is readable beyond the daemon's account" --
    ## either an older daemon's broader DACL (`narrowed_at_start`) or
    ## `-wal`/`-shm` freshly recreated by SQLite under the directory's own
    ## DACL while the daemon keeps running (`renarrowed_while_running`).
    var descriptor: pointer = nil
    var size: int32 = 0
    doAssert convertStringSecurityDescriptorToSecurityDescriptorW(
      newWideCString(EveryoneFullAccessSddl), 1'i32, addr descriptor,
      addr size) != 0, "building the widened DACL for " & path
    doAssert setFileSecurityW(newWideCString(path),
      DaclSecurityInformationFlag, descriptor) != 0,
      "widening " & path & "'s DACL: " & $osLastError()

  proc oneLease(pipe: string) =
    putEnv("RUNQUOTA_SOCKET", pipe)
    var client = runquota_client.connectDefault()
    var session = client.registerSession("store-files-win", "0.1.0")
    var request = resourceRequest("store-files-win", milliCpu(1000),
      bytes(64'u64 * MiB))
    request.commandStatsId = "store-files-win"
    var lease = session.requestLease(request)
    lease.markStarting()
    lease.markRunning(childProcessId = uint64(getCurrentProcessId()))
    lease.finish(outcome = succeeded(), peakMemoryBytes = 1_000_000'u64,
      processCount = 1'u32)
    lease.release()
    session.closeSession()
    client.close()

  proc awaitCapture(pipe: string): bool =
    ## Capture comes on after the pipe is bound, once the store has been
    ## opened and checked; a session opened before that is not recorded.
    putEnv("RUNQUOTA_SOCKET", pipe)
    for _ in 0 ..< 600:
      try:
        var client = runquota_client.connectDefault()
        let text = client.inspectionJson("observations")
        client.close()
        if "\"capture_enabled\":true" in text:
          return true
      except CatchableError:
        discard
      sleep(50)

  proc forceFlush(pipe: string) =
    ## `flushObservationWriter` (`runquota_observation_store/writer.nim`)
    ## runs only for an `rqStatsQuery`/`rqQuerySizing` frame
    ## (`runquota_daemon.nim`'s drain-before-decode) -- an inspection
    ## answer does not reach it. `windows_daemon_fixture.stop` is
    ## `TerminateProcess` on Windows (`std/osproc.terminate`'s own
    ## documented Windows behaviour), with no graceful shutdown to flush
    ## what has not landed in the file yet, so a test that stops the
    ## daemon and then reads the file directly must force this itself
    ## first, with a real stats query.
    putEnv("RUNQUOTA_SOCKET", pipe)
    var client = runquota_client.connectDefault()
    discard client.queryStats(statsSubjectExecutions)
    client.close()

  proc awaitWalFile(db: string): bool =
    for _ in 0 ..< 200:
      if fileExists(db & "-wal"): return true
      sleep(50)
    false

  proc isOwnerAndSystemOnly(path: string): bool =
    ## NOT ``== StoreFileMode``: a file BORN narrow by directory
    ## inheritance gets the owner's and SYSTEM's FULL ``FileAllAccess``
    ## (mode ``0700``, root-analogue bits discarded the same as
    ## ``StoreFileMode``'s), while a file EXPLICITLY narrowed by
    ## ``narrowStoreFiles``/``startStoreFileNarrower`` gets exactly the
    ## owner's read+write (mode ``0600``). Both are equally narrow --
    ## nobody but the owner (and the root-analogue SYSTEM/Administrators,
    ## which `segmentFileMode`'s own projection already discards) has any
    ## access -- so the invariant that actually matters is "no group or
    ## other bit", not which of the two shapes produced it.
    let mode = segmentFileMode(path)
    mode >= 0 and (mode and 0o077) == 0

  proc awaitNarrowedMode(file: string; budgetMillis = 15_000): bool =
    ## `-wal`/`-shm` are narrowed by `startStoreFileNarrower`'s background
    ## thread, not by the write that creates them: a brand-new file is
    ## narrowed on that thread's own cadence, not necessarily by the
    ## instant this process notices it exists.
    var waited = 0
    while waited < budgetMillis:
      if fileExists(file) and segmentFileMode(file) == StoreFileMode:
        return true
      sleep(100)
      waited += 100
    false

  proc startStoreDaemon(prefix, dbPath: string;
                        extraArgs: openArray[string] = []): Daemon =
    ## NOT `windows_daemon_fixture.daemonArgs`: it bakes in
    ## `--no-write-stats`, which the daemon REFUSES together with
    ## `--measurement capture=on` ("contradicts"). Built directly instead,
    ## keeping every OTHER redirection `daemonArgs` makes (nothing of this
    ## test's mutable state reaches outside `result.root`).
    result.root = scratchDir(prefix)
    result.pipe = uniquePipe()
    result.env = hostEnv(result.pipe)
    var args = @["--socket", result.pipe,
      "--host-config", namedHostFile(result.root / "host.toml"),
      "--host-identity-file", result.root / "host-id",
      "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable",
      "--observation-db", dbPath,
      "--measurement", "capture=on"] & pinnedCpuPressureArgs(result.root)
    for arg in extraArgs: args.add(arg)
    launchOwned(result, args)

  suite "observation store files are the daemon's":
    test "created_0600":
      let root = scratchDir("rqm-store-files-win-new")
      defer: removeDir(root)
      let db = root / "observations.sqlite3"
      var daemon = startStoreDaemon("rqm-store-files-win-new-d", db)
      try:
        check awaitCapture(daemon.pipe)
        oneLease(daemon.pipe)
        check awaitWalFile(db)
        for file in [db, db & "-wal", db & "-shm"]:
          checkpoint file
          check awaitNarrowedMode(file)
      finally:
        stop(daemon)

    test "narrowed_at_start":
      let root = scratchDir("rqm-store-files-win-old")
      defer: removeDir(root)
      let db = root / "observations.sqlite3"
      var daemon = startStoreDaemon("rqm-store-files-win-old-d", db)
      try:
        check awaitCapture(daemon.pipe)
        oneLease(daemon.pipe)
        forceFlush(daemon.pipe)
      finally:
        stop(daemon)
      # What an older daemon, or SQLite recreating the file, left behind.
      widenFileDacl(db)
      check segmentFileMode(db) != StoreFileMode
      let rowsBefore = openObservationStore(db).readExecutions().len
      closePooledConnections()
      check rowsBefore >= 1
      daemon = startStoreDaemon("rqm-store-files-win-old-d2", db)
      try:
        check awaitCapture(daemon.pipe)
        check segmentFileMode(db) == StoreFileMode
        oneLease(daemon.pipe)
        forceFlush(daemon.pipe)
      finally:
        stop(daemon)
      check segmentFileMode(db) == StoreFileMode
      check openObservationStore(db).readExecutions().len == rowsBefore + 1
      closePooledConnections()

    test "renarrowed_while_running":
      ## THE GAP THIS PINS: `-wal`/`-shm` SQLite recreates partway through
      ## the daemon's life take the directory's inherited DACL, not the
      ## narrowed one applied once at start -- so a store narrowed only at
      ## start can be broadly readable again, with capture still on, until
      ## the NEXT restart. `store_files.startStoreFileNarrower` (wired into
      ## `runquota_daemon.nim` on the retention sweeper's own interval) is
      ## the fix: it re-narrows on that interval for the rest of the
      ## daemon's life. Falsifying mutation: remove the
      ## `startStoreFileNarrower` call (or the loop it starts) and this
      ## widened `-wal` stays widened until the daemon is restarted, which
      ## this test never does.
      let root = scratchDir("rqm-store-files-win-renarrow")
      defer: removeDir(root)
      let db = root / "observations.sqlite3"
      var daemon = startStoreDaemon("rqm-store-files-win-renarrow-d", db,
        ["--retention-sweep-interval-millis", "300",
         "--retention-max-executions", "1000000",
         "--retention-max-execution-age-millis", "-1"])
      try:
        check awaitCapture(daemon.pipe)
        oneLease(daemon.pipe)
        check awaitWalFile(db)
        widenFileDacl(db & "-wal")
        check segmentFileMode(db & "-wal") != StoreFileMode
        var renarrowed = false
        for _ in 0 ..< 150:
          if segmentFileMode(db & "-wal") == StoreFileMode:
            renarrowed = true
            break
          sleep(100)
        check renarrowed
        # The daemon never restarted, and never stopped being this test's
        # own process: the re-narrow happened while it kept running.
        let stillRunning = daemon.process.running
        check stillRunning
      finally:
        stop(daemon)

    test "born_narrow":
      ## THE RACE THIS PINS, DISTINCT FROM `renarrowed_while_running`'s:
      ## for a directory THIS DAEMON ITSELF CREATES (an explicitly named
      ## ``--observation-db`` whose directory does not exist yet),
      ## `narrowStoreDirectory` gives it an inheritable owner-and-SYSTEM
      ## DACL at the moment of creation, so a file SQLite creates under
      ## it later never takes a wider ambient default even for the
      ## instant it would take `startStoreFileNarrower`'s backstop pass
      ## to catch it. This test polls far faster (5 ms) than that
      ## backstop's interval (1000 ms): a mode already narrow this soon
      ## after `-wal` exists cannot be the backstop's doing, only the
      ## directory having been narrow since its own creation.
      ##
      ## NOT an already-existing directory: `narrowStoreDirectory` never
      ## retrofits one (see its own doc comment -- an existing directory
      ## may be the host-wide state directory `hostStateDirectoryRefusal`
      ## verifies and REFUSES rather than repairs, and this test must not
      ## pin behaviour that would defeat that check).
      let root = scratchDir("rqm-store-files-win-bornnarrow")
      defer: removeDir(root)
      let storeDir = root / "state"
      check not dirExists(storeDir)
      let db = storeDir / "observations.sqlite3"
      var daemon = startStoreDaemon("rqm-store-files-win-bornnarrow-d", db)
      try:
        check awaitCapture(daemon.pipe)
        # BORN NARROW, BEFORE ANY LEASE: narrowStoreDirectory creates the
        # directory at daemon startup, ahead of
        # createStoreFile/openObservationStore -- by the time the daemon
        # is ready to serve, the directory it just made is already
        # narrow.
        check isOwnerAndSystemOnly(storeDir)
        oneLease(daemon.pipe)
        var sawWal = false
        var narrowAtFirstSight = false
        for _ in 0 ..< 2000:
          if fileExists(db & "-wal"):
            sawWal = true
            narrowAtFirstSight = isOwnerAndSystemOnly(db & "-wal")
            break
          sleep(5)
        check sawWal
        check narrowAtFirstSight
      finally:
        stop(daemon)
else:
  import std/unittest
  suite "observation store files are the daemon's":
    test "created_0600":
      skip()
    test "narrowed_at_start":
      skip()
