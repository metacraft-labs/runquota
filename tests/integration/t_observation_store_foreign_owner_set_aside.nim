## A store another account owns is set aside, and capture comes on.
##
## THE DEFECT. A host-wide daemon found its observation store owned by the
## account of an earlier per-user daemon (the operator's), refused it as not
## its own, and ran with capture off at every start. Clearing it needed a
## root `chown`. The specified answer (RunQuota-Observation-Store, "A store
## another account owns is set aside, not refused") is the one the fleet
## spool already has: rename what is not provably the daemon's aside, inside
## the daemon's own directory, and start a fresh store.
##
## WHAT IS ASSERTED, against the real `runquotad` running as one account and
## a store file owned by another:
##
## * set_aside. The store's directory is the daemon's. The foreign store and
##   its `-wal` are renamed to `<store>.set-aside-<seconds>` (and `-wal`),
##   with their owner and bytes unchanged; a new store owned by the daemon,
##   mode 0600, takes the name; the daemon logs the move, naming both uids;
##   and capture is enabled. Falsifying mutation: not calling the set-aside
##   (`store_files.setAsideStoreNotOwnedBy`) leaves the foreign store in
##   place, nothing renamed, and capture disabled -- the field observation.
## * left_in_a_foreign_directory. The store's directory belongs to the other
##   account (writable by the daemon's, so a rename would succeed). Nothing
##   is moved and capture stays off: a directory somebody else controls is
##   not one whose entries the daemon may rearrange. Mutation: dropping the
##   directory check renames the store there.
##
## REAL CREDENTIALS, NO SEAM. A file owned by another uid needs a second
## account, so the scenarios run as the root of a user namespace with
## subordinate ids (`tests/support/class_socket_accounts`): the daemon runs
## as `rqd` (1001) and the store belongs to `member` (1002), and the
## ownership the daemon reads is the kernel's. Where the accounts cannot be
## arranged the cases are SKIPPED, saying why, as `t_class_sockets` is.

import ../support/reasoned_skip

when defined(linux):
  import std/[os, osproc, posix, strtabs, strutils, tempfiles, times,
    unittest]

  import class_socket_accounts
  import daemon_binary
  import user_namespaces

  const
    BinariesEnvVar = "RUNQUOTA_TEST_FOREIGN_STORE_BIN"
    StoreName = "observations.sqlite3"
    ReadyBudgetSeconds = 30.0

  var failures: seq[string] = @[]

  template expect(condition: bool; what: string) =
    if not condition:
      let at = instantiationInfo()
      failures.add(what & " (line " & $at.line & ")")
      echo "  FAILED: " & what

  proc ownerOf(path: string): int =
    var info: Stat
    if lstat(path.cstring, info) != 0: return -1
    int(info.st_uid)

  proc modeOf(path: string): int =
    var info: Stat
    if lstat(path.cstring, info) != 0: return -1
    int(info.st_mode) and 0o777

  proc setAsideNames(dir: string): seq[string] =
    for kind, path in walkDir(dir):
      if ".set-aside-" in path.extractFilename:
        result.add(path.extractFilename)

  type Scenario = object
    root, bin, run, store: string

  proc newScenario(tag: string): Scenario =
    ## Binaries every account can run, and a rendezvous directory as the
    ## install step provisions it: the daemon's account, the rendezvous
    ## group, 0750.
    result.root = createTempDir("rqfs-" & tag & "-", "", "/tmp")
    setFilePermissions(result.root, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    result.bin = result.root / "bin"
    createDir(result.bin)
    for source in getEnv(BinariesEnvVar).split(','):
      let target = result.bin / source.extractFilename
      copyFile(source, target)
      setFilePermissions(target, {fpUserRead, fpUserWrite, fpUserExec,
        fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    setFilePermissions(result.bin, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    result.run = result.root / "run"
    createDir(result.run)
    chownTo(result.run, RqdAccount, RendezvousGroup.gid)
    setFilePermissions(result.run, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec})

  proc plantForeignStore(dir: string) =
    ## The field shape: the store file belongs to another account, and the
    ## `-wal` beside it to the daemon's, as on the host where it was found.
    let store = dir / StoreName
    writeFile(store, "")
    chownTo(store, MemberAccount)
    setFilePermissions(store, {fpUserRead, fpUserWrite})
    writeFile(store & "-wal", "")
    chownTo(store & "-wal", RqdAccount)
    setFilePermissions(store & "-wal", {fpUserRead, fpUserWrite})

  proc runDaemonUntilCaptureDecided(scenario: Scenario; stateDir: string):
      string =
    ## Starts `runquotad` as `rqd` with capture on and the store at
    ## `scenario.store`, waits until it has said whether capture is on, stops
    ## it and returns what it logged. Its output goes to a file it opens as
    ## its own account (see `t_class_sockets.startDaemon` on why not a pipe).
    let log = scenario.root / "daemon.log"
    writeFile(log, "")
    chownTo(log, RqdAccount)
    let sh = findExe("sh")
    if sh.len == 0:
      raise newException(OSError, "no `sh` on PATH to start runquotad")
    var env = newStringTable(modeCaseSensitive)
    env["PATH"] = getEnv("PATH")
    env["HOME"] = stateDir
    env["RUNQUOTA_ENDPOINT_SCOPE"] = "host"
    env["RUNQUOTA_ENDPOINT_GROUP"] = RendezvousGroup.name
    env["RUNQUOTA_ENDPOINT_OWNER_UID"] = $RqdAccount.uid
    env["RUNQUOTA_CGROUP_ROOT"] = "off"
    let args = @["-c", "log=$1; shift; exec \"$@\" >>\"$log\" 2>&1", "sh",
      log, scenario.bin / "runquotad",
      "--socket", scenario.run / "runquotad.sock",
      "--host-identity-file", stateDir / "host-id",
      "--observation-db", scenario.store,
      "--measurement", "capture=on",
      "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable",
      "--cpu-pressure-file", stateDir / "cpu-pressure"]
    writeFile(stateDir / "cpu-pressure",
      "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
      "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
    chownTo(stateDir / "cpu-pressure", RqdAccount)
    let daemon = startAs(RqdAccount, sh, args, env)
    try:
      let deadline = epochTime() + ReadyBudgetSeconds
      while epochTime() < deadline:
        result = readFile(log)
        if "capture enabled" in result or "capture disabled" in result or
            not daemon.running:
          break
        sleep(50)
    finally:
      if daemon.running:
        daemon.terminate()
        discard daemon.waitForExit(15_000)
      daemon.close()
    result = readFile(log)

  proc stateDirFor(scenario: Scenario): string =
    result = scenario.root / "state"
    createDir(result)
    chownTo(result, RqdAccount)
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

  proc scenarioSetAside() =
    var scenario = newScenario("aside")
    let state = stateDirFor(scenario)
    # THE DAEMON'S OWN DIRECTORY, holding a store it does not own.
    let dir = scenario.root / "observations"
    createDir(dir)
    chownTo(dir, RqdAccount)
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
    scenario.store = dir / StoreName
    plantForeignStore(dir)
    let log = runDaemonUntilCaptureDecided(scenario, state)
    echo "  daemon said:\n" & log.indent(4)
    let aside = setAsideNames(dir)
    echo "  set aside: " & $aside
    var asideStore = ""
    for name in aside:
      if not name.endsWith("-wal") and not name.endsWith("-shm"):
        asideStore = dir / name
    expect asideStore.len > 0, "the foreign store was renamed aside"
    if asideStore.len > 0:
      expect ownerOf(asideStore) == MemberAccount.uid,
        "the set-aside store keeps its owner"
      expect fileExists(asideStore & "-wal"),
        "the store's -wal went aside with it"
    expect fileExists(scenario.store), "a store exists under the name"
    expect ownerOf(scenario.store) == RqdAccount.uid,
      "the new store is the daemon's"
    expect modeOf(scenario.store) == 0o600, "the new store is 0600"
    expect "set aside" in log and "uid " & $MemberAccount.uid in log and
      "uid " & $RqdAccount.uid in log,
      "the daemon logged the move, naming both uids"
    expect "capture enabled" in log, "capture came on"
    expect "capture disabled" notin log, "capture was not refused"

  proc scenarioLeftInForeignDirectory() =
    var scenario = newScenario("foreigndir")
    let state = stateDirFor(scenario)
    # SOMEBODY ELSE'S DIRECTORY, writable by the daemon's account, so the
    # only thing that keeps the store in place is the directory check.
    let dir = scenario.root / "observations"
    createDir(dir)
    chownTo(dir, MemberAccount)
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupWrite, fpGroupExec, fpOthersRead, fpOthersWrite,
      fpOthersExec})
    scenario.store = dir / StoreName
    plantForeignStore(dir)
    let log = runDaemonUntilCaptureDecided(scenario, state)
    echo "  daemon said:\n" & log.indent(4)
    expect setAsideNames(dir).len == 0, "nothing was renamed"
    expect ownerOf(scenario.store) == MemberAccount.uid,
      "the foreign store stayed where it was"
    # ANTI-VACUITY: the daemon must have got as far as judging the store. A
    # daemon that refused its arguments says neither line, and would pass
    # "capture stayed off" without ever looking at the store.
    expect "is owned by uid " & $MemberAccount.uid in log,
      "the daemon judged the store and named its owner"
    expect "capture enabled" notin log, "capture stayed off"
    expect "capture disabled" in log, "the daemon said capture is off"

  proc insideMain(scenario: string): int =
    usePrivateTmp()
    let made = createTempDir("rqfs-accounts-", "", "/tmp")
    try:
      prepareAccounts(made)
      case scenario
      of "set_aside": scenarioSetAside()
      of "left_in_a_foreign_directory": scenarioLeftInForeignDirectory()
      else: failures.add("unknown scenario " & scenario)
    except CatchableError as error:
      failures.add("the scenario raised: " & error.msg)
    finally:
      removeDir(made)
    if failures.len == 0:
      echo "SCENARIO PASSED"
      0
    else:
      echo "SCENARIO FAILED: " & failures.join(" | ")
      1

  if existsEnv(InsideEnvVar):
    quit(insideMain(getEnv(InsideEnvVar)))

  template runScenario(name: string) =
    let unavailable = accountsUnavailable()
    if unavailable.len > 0:
      echo "SKIPPED: two accounts cannot be arranged here: " & unavailable
      skip()
    elif (let refused = userNamespaceUnavailable(["--mount"]);
          refused.len > 0):
      # As in `t_class_sockets`: tools and ids present but the kernel
      # refuses the namespace is a missing prerequisite, not a skip.
      echo "  PREREQUISITE MISSING: " & refused
      check false
    else:
      let (code, output) = enterAccountsHost(name,
        [(BinariesEnvVar, daemonPath())])
      echo output
      check code == 0

  suite "observation_store_foreign_owner":
    test "set_aside":
      runScenario("set_aside")
    test "left_in_a_foreign_directory":
      runScenario("left_in_a_foreign_directory")
else:
  import std/unittest

  suite "observation_store_foreign_owner":
    for name in ["set_aside", "left_in_a_foreign_directory"]:
      test name:
        skipBecause("the two-account helper has no implementation on " &
          "this platform yet; ownership by another account cannot be " &
          "arranged here")
