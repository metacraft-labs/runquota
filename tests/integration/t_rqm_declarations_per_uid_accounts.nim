## Growth declarations under real, distinct accounts: a uid other than root
## holds at most `MaxDeclarationsPerUid` of the daemon's `MaxDeclarations`
## (`runquota expect-growth`), so one user cannot use up the host-wide table
## for the others, and root -- who may replace or reset any declaration --
## has no share of its own.
##
## RAN ON: Linux (x86_64), accounts in a user namespace with subordinate ids
## (`tests/support/class_socket_accounts`). The single-account half (the
## 257th declaration of one uid refused, the count surviving a restart) is
## `t_rqm_declared_growth`; this file is the part that needs two users and
## root, which the declaring uid is taken from: peer credentials.
##
## WHAT IS GUARDED, and the change to the daemon each step fails under.
##
## * `member` makes 256 declarations (the control: all accepted) and its
##   257th is refused naming the limit and its uid. Mutation: drop the
##   per-uid check -- the 257th is accepted.
## * `outsider`, a second uid, may still declare while `member`'s share is
##   full. Mutation: compare the host-wide count (or any uid's) against the
##   share instead of the caller's -- `outsider` is refused.
## * root makes 257 declarations of its own, all accepted. Mutation: apply
##   the share to root too -- its 257th is refused.
## * root replacing one of `member`'s declarations moves that place to root:
##   `member` may then declare one more, and no further. Mutation: leave the
##   place with the uid it was taken from -- `member` is still refused.
## * root resetting one of `member`'s declarations frees `member`'s place.
##   Mutation: a reset that does not give back the declaring uid's place --
##   `member` is still refused.
## * After a restart, the shares are rebuilt from the store: `member` is
##   refused again at 256 (one of them now root's). Mutation: count the
##   loaded rows host-wide only -- `member` is accepted.
##
## HOW IT RUNS. As `t_class_sockets`: the suite re-executes this binary as
## the root of a user namespace (`enterAccountsHost`), which creates the
## accounts and runs the scenario -- a real `runquotad` as `rqd`, and the
## shipped `runquota` CLI as `member`, `outsider` and root. A host without
## the namespace tools or a subordinate id range reports the case SKIPPED,
## with the reason; one that refuses the namespace FAILS, naming it.
##
## NO MOCKS: the kernel's peer credentials of real, distinct uids, the real
## daemon and CLI, and a real estimate store.

import ../support/reasoned_skip

when defined(linux):
  import std/[os, osproc, posix, streams, strtabs, strutils, tempfiles,
    times, unittest]

  import class_socket_accounts
  import daemon_binary
  import user_namespaces

  const
    Share = 256
      ## `MaxDeclarationsPerUid`, written out: the spec's figure is what is
      ## under test, not whatever the constant says.
    BinariesEnvVar = "RUNQUOTA_TEST_DECLARATION_ACCOUNTS_BIN"
    MiB = 1024'u64 * 1024'u64
    # Root of the accounts host, in the rendezvous group so it reaches the
    # endpoint by the same permission check every other client does.
    Root = Account(name: "root", uid: 0, gid: 0, groups: @[0, 1500])

  type
    Host = object
      root, bin, run, state, socket, hostFile: string
      daemon: Process
      env: StringTableRef

  var failures: seq[string] = @[]

  template expect(condition: bool; what: string) =
    if not condition:
      let at = instantiationInfo()
      failures.add(what & " (line " & $at.line & ")")
      echo "  FAILED: " & what

  proc newHost(): Host =
    ## A scratch host as `t_class_sockets` arranges one: binaries every
    ## account can run, the daemon's state directory, and the rendezvous
    ## directory as the install step provisions it.
    result.root = createTempDir("rqdecl-", "", "/tmp")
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
    result.state = result.root / "state"
    createDir(result.state)
    chownTo(result.state, RqdAccount)
    setFilePermissions(result.state, {fpUserRead, fpUserWrite, fpUserExec})
    result.run = result.root / "run"
    createDir(result.run)
    chownTo(result.run, RqdAccount, RendezvousGroup.gid)
    setFilePermissions(result.run, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec})
    result.socket = result.run / "runquotad.sock"
    result.hostFile = result.root / "host.toml"
    writeFile(result.hostFile, "schema = \"runquota.host-config.v1\"\n")
    setFilePermissions(result.hostFile, {fpUserRead, fpUserWrite,
      fpGroupRead, fpOthersRead})
    result.env = newStringTable(modeCaseSensitive)
    result.env["PATH"] = getEnv("PATH")
    result.env["HOME"] = result.state
    result.env["RUNQUOTA_ENDPOINT_SCOPE"] = "host"
    result.env["RUNQUOTA_ENDPOINT_GROUP"] = RendezvousGroup.name
    result.env["RUNQUOTA_ENDPOINT_OWNER_UID"] = $RqdAccount.uid
    result.env["RUNQUOTA_SOCKET"] = result.socket
    result.env["RUNQUOTA_CGROUP_ROOT"] = "off"

  proc startDaemon(host: var Host): bool =
    ## `runquotad` as `rqd`, its output to a file (nothing reads it while it
    ## runs, and a pipe would fill); true once its endpoint exists.
    let log = host.root / "daemon.log"
    if not fileExists(log):
      writeFile(log, "")
      chownTo(log, RqdAccount)
    let args = @["-c", "log=$1; shift; exec \"$@\" >>\"$log\" 2>&1", "sh",
      log, host.bin / "runquotad",
      "--socket", host.socket, "--host-config", host.hostFile,
      "--host-identity-file", host.state / "host-id",
      "--estimate-db", host.state / "est.sqlite", "--no-write-stats",
      "--ambient-sample-interval-millis", "0",
      "--memory-pressure-source", "unavailable",
      "--cpu-pressure-file", host.state / "cpu-pressure",
      "--load-file", host.state / "load",
      "--cpu-milli", "2000", "--memory-bytes", $(8'u64 * 1024'u64 * MiB)]
    host.daemon = startAs(RqdAccount, findExe("sh"), args, host.env)
    let deadline = epochTime() + 30.0
    while epochTime() < deadline:
      if not host.daemon.running:
        echo "  runquotad exited: " & readFile(log)
        return false
      var info: Stat
      if lstat(host.socket.cstring, info) == 0:
        return true
      sleep(20)
    echo "  runquotad did not bind: " & readFile(log)
    false

  proc stopDaemon(host: var Host) =
    if host.daemon != nil:
      if host.daemon.running:
        host.daemon.terminate()
      discard host.daemon.waitForExit(30_000)
      host.daemon.close()
      host.daemon = nil

  proc cliAs(host: Host; account: Account; args: openArray[string]):
      tuple[code: int; output: string] =
    let process = startAs(account, host.bin / "runquota", args, host.env)
    process.inputStream.close()
    let output = process.outputStream.readAll()
    let code = process.waitForExit()
    process.close()
    (code: code, output: output.strip())

  proc declare(host: Host; account: Account; id: string; size = "2G"):
      tuple[code: int; output: string] =
    host.cliAs(account, ["expect-growth", id, "--to", size])

  proc refusedForShare(answer: tuple[code: int; output: string];
                       uid: int): bool =
    answer.code == 1 and ("uid " & $uid) in answer.output and
      ($Share) in answer.output

  proc scenario() =
    var host = newHost()
    defer:
      host.stopDaemon()
      removeDir(host.root)
    if not host.startDaemon():
      failures.add("runquotad did not start")
      return
    # THE CONTROL: a full share is accepted.
    var accepted = 0
    for i in 0 ..< Share:
      if host.declare(MemberAccount, "m" & $i).code == 0:
        inc accepted
    expect accepted == Share, "member's " & $Share &
      " declarations are accepted (" & $accepted & ")"
    let over = host.declare(MemberAccount, "m-over")
    echo "  member past its share: " & over.output
    expect over.refusedForShare(MemberAccount.uid),
      "member's 257th declaration is refused naming uid " &
        $MemberAccount.uid & " and the limit " & $Share
    # A SECOND USER is not blocked by the first one's full share.
    let other = host.declare(OutsiderAccount, "o0")
    echo "  outsider: " & other.output
    expect other.code == 0,
      "a second uid declares while the first uid's share is full"
    # ROOT HAS NO SHARE.
    var rootAccepted = 0
    for i in 0 .. Share:
      if host.declare(Root, "r" & $i).code == 0:
        inc rootAccepted
    expect rootAccepted == Share + 1, "root's " & $(Share + 1) &
      " declarations are accepted (" & $rootAccepted & ")"
    # ROOT TAKING OVER a declaration moves its place to root.
    let taken = host.declare(Root, "m0", "3G")
    expect taken.code == 0, "root replaces member's declaration m0"
    let shown = host.cliAs(MemberAccount, ["expect-growth", "m0"])
    expect "declared by uid 0" in shown.output,
      "m0 is root's after the replacement: " & shown.output
    expect host.declare(MemberAccount, "m-over").code == 0,
      "member declares again once root took one of its places"
    expect host.declare(MemberAccount, "m-over2").refusedForShare(
      MemberAccount.uid), "member is refused again at a full share"
    # ROOT RESETTING one of member's declarations frees member's place.
    let reset = host.cliAs(Root, ["expect-growth", "m1", "--reset"])
    expect reset.code == 0, "root resets member's declaration m1: " &
      reset.output
    expect host.declare(MemberAccount, "m-over2").code == 0,
      "member declares again once root reset one of its declarations"
    # THE SHARES ARE REBUILT FROM THE STORE on a restart.
    host.stopDaemon()
    removeFile(host.socket)
    if not host.startDaemon():
      failures.add("runquotad did not restart")
      return
    let afterRestart = host.declare(MemberAccount, "m-over3")
    echo "  member after the restart: " & afterRestart.output
    expect afterRestart.refusedForShare(MemberAccount.uid),
      "member's share is full again after the restart"
    expect host.declare(OutsiderAccount, "o1").code == 0,
      "outsider still declares after the restart"

  proc insideMain(): int =
    echo "RAN ON: " & accountsPlatform()
    let made = createTempDir("rqdecl-accounts-", "", "/tmp")
    try:
      prepareAccounts(made)
      scenario()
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
    quit(insideMain())

  suite "rqm_declarations_per_uid_accounts":
    test "one uid cannot use up the growth-declaration table for the others":
      let unavailable = accountsUnavailable()
      if unavailable.len > 0:
        skipBecause("two accounts cannot be arranged here: " & unavailable)
      elif (let refused = userNamespaceUnavailable(["--mount"]);
            refused.len > 0):
        # A skip here would let a runner that restricts user namespaces
        # report the per-uid share as untested-but-green.
        echo "  PREREQUISITE MISSING: " & refused
        check false
      else:
        let binaries = [daemonPath(), cliPath(), getAppFilename()].join(",")
        let (code, output) = enterAccountsHost("declarations",
          [(BinariesEnvVar, binaries)])
        echo output
        check code == 0
else:
  import std/unittest

  suite "rqm_declarations_per_uid_accounts":
    test "one uid cannot use up the growth-declaration table for the others":
      skipBecause("no two-account helper for this platform yet " &
        "(tests/support/class_socket_accounts)")
