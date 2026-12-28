## `runquota config` against a real `runquotad`: the verb writes the host
## budget file, the daemon reloads it, and leases already in flight are
## treated the way RunQuota decides for a budget changed under a running
## daemon.
##
## A PRIVATE DAEMON AND A PRIVATE FILE, ALWAYS. The daemon is started with
## `--socket` on a scratch endpoint and `--host-config` on a scratch file, and
## every CLI invocation passes `--file` for the same file and reaches the
## daemon through `RUNQUOTA_SOCKET`. Nothing here reads, writes or reloads the
## host's real `runquotad.toml`, and nothing talks to the host's daemon: a
## test that did would change the budget of every workspace on the machine.
##
## NO MOCKS. The shipped `runquota` and `runquotad` binaries, a real endpoint,
## real files; the leases are taken with the real client library. The one
## stand-in is the daemon's CPU pressure input, pinned to a zero-pressure file
## through its supported `--cpu-pressure-file` override so the result does not
## depend on the shared host's load.

import private_broker_owner
import std/[os, osproc, sequtils, streams, strutils, unittest]

from runquota_ipc import endpointDirectoryPermissions, endpointForPath
import runquota_client
import runquota_core
from runquota_protocol import NamedPoolCapWire
import daemon_binary
import daemon_endpoint
import pinned_cpu_pressure
from runquota_core/child_process import runCapturedProcess
import scratch_root

const GiB = 1024'u64 * 1024'u64 * 1024'u64

proc scratchRoot(name: string): string =
  result = getTempDir() / ("rq-hostcfg-" & $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)

proc rendezvousDir(root: string; fixturePolicy: var PrivateBrokerCallerPolicyBinding): string =
  result = root / "ep"
  createDir(result)
  fixturePolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(result))
  setFilePermissions(result, endpointDirectoryPermissions())

proc hostStateDir(root: string): string =
  result = root / "state"
  createDir(result)
  setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec,
    fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

type DaemonHandle = object
  process: Process
  startup: seq[string]

proc startDaemon(socketPath, hostConfig, stateDir: string;
                 extraArgs: openArray[string] = []): DaemonHandle =
  var args = @["--socket", socketPath, "--host-config", hostConfig,
    "--host-identity-file", stateDir / "host-id",
    "--ambient-sample-interval-millis", "0", "--no-write-stats",
    # Admission here must depend on the ledger alone, not on how busy this
      # machine happens to be.
    "--memory-pressure-source", "unavailable"]
  args.add(pinnedCpuPressureArgs(stateDir))
  for arg in extraArgs:
    args.add(arg)
  let process = startProcess(daemonPath(), args = args,
    options = {poStdErrToStdOut})
  # Not yet owned by any `defer` of the caller: a failed startup stops the
  # daemon here, a Defect from `doAssert` included, so a bind wait that times
  # out does not leave a running daemon behind.
  var started = false
  try:
    for _ in 0 ..< 400:
      if endpointIsBound(socketPath): break
      sleep(25)
    doAssert endpointIsBound(socketPath), "runquotad did not bind " & socketPath
    let startup = readRequiredStartupLines(process, 3,
      "t_runquota_config_reload")
    started = true
    return DaemonHandle(process: process, startup: startup)
  finally:
    if not started:
      process.kill()
      discard process.waitForExit(5000)
      process.close()

proc stop(handle: var DaemonHandle) =
  if handle.process.running:
    handle.process.terminate()
    discard handle.process.waitForExit(5000)
  if handle.process.running:
    handle.process.kill()
    discard handle.process.waitForExit(5000)
  handle.process.close()

type CliResult = object
  output: string
  code: int

proc runCli(args: varargs[string]): CliResult =
  var argv: seq[string] = @[]
  for arg in args:
    argv.add(arg)
  let captured = runCapturedProcess(cliPath(), argv, options = {})
  doAssert captured.failure.len == 0, captured.failure
  result = CliResult(output: captured.output & captured.error,
    code: captured.exitCode)
  checkpoint "runquota " & argv.join(" ") & " -> " & $result.code & "\n" &
    result.output

proc request(label: string; memoryGiB: uint64): ResourceRequest =
  resourceRequest(label, milliCpu(1000), bytes(memoryGiB * GiB))

proc offerOne(session: var RunQuotaSession; id: uint64; label: string;
              memoryGiB: uint64): OfferedLease =
  let decisions = session.offerCandidates([toCandidate(id,
    request(label, memoryGiB))])
  doAssert decisions.len == 1
  decisions[0]

proc pollFor(session: var RunQuotaSession; id: uint64): OfferedLease =
  ## The decision for candidate `id`, from `GrantNext`.
  for _ in 0 ..< 40:
    for decision in session.pollNextGrant():
      if decision.clientCandidateId == id:
        return decision
    sleep(25)
  doAssert false, "no decision for candidate " & $id

suite "runquota config and a running daemon":

  test "set writes the file, the daemon reloads, and leases follow the rule":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("reload")
    defer: removeScratchRoot(root)
    var endpointPolicy1: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy1)
    let socket = rendezvousDir(root, endpointPolicy1) / "d.sock"
    let state = hostStateDir(root)
    let file = root / "etc" / "runquotad.toml"
    createDir(root / "etc")
    putEnv("RUNQUOTA_SOCKET", socket)

    # The first write starts from the template, into a directory the "install
    # step" (this test) provisioned. No daemon runs yet, which is not an error.
    let first = runCli("config", "set", "machine.memory_bytes", "8GiB",
      "--file", file)
    check first.code == 0
    check "wrote " & file in first.output
    check "no runquotad answers" in first.output
    check "memory_bytes = 8589934592   # 8 GiB" in readFile(file)
    check "# RunQuota host budget." in readFile(file)

    var daemon = startDaemon(socket, file, state)
    defer: daemon.stop()
    var client = connect(endpointForPath(socket))
    defer: client.close()
    var one = client.registerSession("one", "1")
    var two = client.registerSession("two", "1")

    var held = one.offerOne(1, "held", 6)
    check held.lease.active and not held.queued
    let waiting = two.offerOne(2, "waiting", 6)
    check waiting.queued

    # ---- GROW: the queued lease is granted by the reload ---------------
    let grow = runCli("config", "set", "machine.memory_bytes", "16GiB",
      "--file", file)
    check grow.code == 0
    check "runquotad reloaded its host configuration" in grow.output
    check "memory_bytes = 17179869184 (16 GiB)" in grow.output
    check "1 queued lease(s) granted" in grow.output
    check "from " & file in grow.output
    var promoted = two.pollFor(2)
    check promoted.lease.active and not promoted.queued

    # ---- SHRINK: granted leases stay granted ---------------------------
    # 12 GiB is held now. A 5 GiB request fits 16 but not what is left, so it
    # queues, and a 14 GiB one queues too; then the budget drops to 8 GiB.
    let small = one.offerOne(3, "small", 5)
    check small.queued
    let doomed = two.offerOne(4, "doomed", 14)
    check doomed.queued
    let shrink = runCli("config", "set", "machine.memory_bytes", "8GiB",
      "--file", file)
    check shrink.code == 0
    check "memory_bytes = 8589934592 (8 GiB)" in shrink.output
    check "over the new budget" in shrink.output
    # Both granted leases are still the daemon's, and still releasable.
    let status = client.daemonStatus()
    check status.activeLeases == 2'u32
    # The 14 GiB request can never fit 8 GiB: denied, not left waiting.
    let denial = two.pollFor(4)
    check not denial.lease.active
    check denial.diagnostic.message ==
      "lease request exceeds machine memory budget: local " &
      "(requested 14 GiB, budget 8 GiB)"
    # The 5 GiB one fits 8 GiB but not while 12 GiB is held: still queued.
    var stillQueued = true
    for decision in one.pollNextGrant():
      if decision.clientCandidateId == 3'u64:
        stillQueued = decision.queued
    check stillQueued
    # Releasing brings the held total under the new budget, and admits it.
    held.lease.release()
    promoted.lease.release()
    let admitted = one.pollFor(3)
    check admitted.lease.active and not admitted.queued

    # ---- A request larger than the new budget is refused outright ------
    let tooBig = one.offerOne(5, "too-big", 9)
    check not tooBig.lease.active
    check tooBig.diagnostic.message ==
      "lease request exceeds machine memory budget: local " &
      "(requested 9 GiB, budget 8 GiB)"
    # AND WHICH DAEMON REFUSED, through a real one: this is the
    # `OfferCandidates` denial path, and the detail is the fact that
    # otherwise takes finding the process and reading its command line. The
    # pid is not asserted literally -- the daemon was started by
    # `startProcess` and this test does not own the number -- but its
    # presence is the contract (`t_denial_names_the_amounts.nim`).
    check tooBig.diagnostic.detail.startsWith("refused by runquotad pid ")
    check "one runquotad serves the whole host" in tooBig.diagnostic.detail

    # ---- A hand edit that does not parse changes nothing ---------------
    writeFile(file, readFile(file) & "[[network]]\n")
    let broken = runCli("config", "reload")
    check broken.code == 1
    check "runquotad did not reload" in broken.output
    check file & ":" in broken.output
    check "unsupported table header" in broken.output
    check "budget in force is unchanged" in broken.output
    let show = runCli("config", "show", "--file", file)
    check "memory_bytes = 8589934592 (8 GiB)" in show.output
    check "read from: " & file in show.output
    # And `config set` refuses to build on a file it cannot read.
    let refused = runCli("config", "set", "pools.compile", "2", "--file", file)
    check refused.code == 1
    check "unsupported table header" in refused.output

    # ---- unset returns a key to its default ----------------------------
    writeFile(file, "schema = \"runquota.host-config.v1\"\n[machine]\n" &
      "memory_bytes = 8589934592\n[pools]\ncompile = 2\n")
    check runCli("config", "reload").code == 0
    let unset = runCli("config", "unset", "pools.compile", "--file", file)
    check unset.code == 0
    check "pools compile" notin unset.output
    check "compile" notin readFile(file)
    check "memory_bytes = 8589934592" in readFile(file)

    var small3 = admitted
    small3.lease.release()
    one.closeSession()
    two.closeSession()

  test "an unknown key or table is named and skipped, and the rest applies":
    # The daemon guide, "Unknown keys and tables", through a real daemon. Mutation: a reader that refuses again stops the
    # daemon at start (no bind); one that drops the entries leaves status,
    # its JSON, `config show` and `config reload` without them.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("skipped")
    defer: removeScratchRoot(root)
    var endpointPolicy: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    let socket = rendezvousDir(root, endpointPolicy) / "d.sock"
    let state = hostStateDir(root)
    let file = root / "runquotad.toml"
    putEnv("RUNQUOTA_SOCKET", socket)
    writeFile(file, "schema = \"runquota.host-config.v1\"\n" &
      "[machine]\nmemory_bytes = " & $(6'u64 * GiB) & "\n" &
      "colour = \"blue\"\n" &
      "[network]\nmtu = 9000\n")
    var daemon = startDaemon(socket, file, state)
    defer: daemon.stop()
    let startup = daemon.startup.join("\n")
    checkpoint startup
    check file & ":4: unknown key `colour` in [machine], skipped" in startup
    check file & ":5: unknown table `[network]` and its keys, skipped" in
      startup
    # The rest of the file is in force.
    let json = runCli("status", "--json")
    check json.code == 0
    check "\"memory_bytes\":" & $(6'u64 * GiB) in json.output
    check "\"host_config_skipped\":[{\"path\":" in json.output
    check "\"section\":\"machine\",\"key\":\"colour\"" in json.output
    check "\"section\":\"network\",\"key\":null" in json.output
    let plain = runCli("status")
    check "warning: host file " & file &
      ":4: unknown key `colour` in [machine], skipped" in plain.output
    let show = runCli("config", "show", "--file", file)
    check "memory_bytes = " & $(6'u64 * GiB) in show.output
    check ":5: unknown table `[network]` and its keys, skipped" in show.output
    # A reload of a file with a new unknown key succeeds and names it.
    writeFile(file, readFile(file) & "[admission]\nload-mode = \"report\"\n")
    let reload = runCli("config", "reload")
    check reload.code == 0
    check ":8: unknown key `load-mode` in [admission], skipped" in
      reload.output
    check "load-mode" in runCli("status", "--json").output

  test "a flag pins its key across a reload, and the verb says so":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("pinned")
    defer: removeScratchRoot(root)
    var endpointPolicy2: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy2)
    let socket = rendezvousDir(root, endpointPolicy2) / "d.sock"
    let state = hostStateDir(root)
    let file = root / "runquotad.toml"
    putEnv("RUNQUOTA_SOCKET", socket)
    writeFile(file, "schema = \"runquota.host-config.v1\"\n")
    var daemon = startDaemon(socket, file, state,
      ["--memory-bytes", $(4'u64 * GiB)])
    defer: daemon.stop()
    let answer = runCli("config", "set", "machine.memory_bytes", "32GiB",
      "--file", file)
    check answer.code == 0
    check "memory_bytes = 4294967296 (4 GiB)" in answer.output
    check "pinned by runquotad flags" in answer.output
    check "machine.memory_bytes" in answer.output

  test "a pool a session declares: admitted, under the file, gone with it":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    # A daemon started with NO budget flags -- what reprobuild's auto-spawn
    # and the installed service both start now -- and a client that declares
    # the pools its work uses.
    let root = scratchRoot("declared")
    defer: removeScratchRoot(root)
    var endpointPolicy3: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy3)
    let socket = rendezvousDir(root, endpointPolicy3) / "d.sock"
    let state = hostStateDir(root)
    let file = root / "runquotad.toml"
    putEnv("RUNQUOTA_SOCKET", socket)
    writeFile(file, "schema = \"runquota.host-config.v1\"\n")
    var daemon = startDaemon(socket, file, state)
    defer: daemon.stop()
    var client = connect(endpointForPath(socket))
    defer: client.close()
    check client.supportsPoolDeclarations()
    var session = client.registerSession("build", "1")

    proc pooled(id: uint64; pool: string): OfferedLease =
      var req = request("pooled-" & $id, 1)
      req.resources = req.resources.withNamedPool(pool, 1'u32)
      let decisions = session.offerCandidates([toCandidate(id, req)])
      doAssert decisions.len == 1
      decisions[0]

    # Undeclared, the pool does not exist on this daemon: refused outright.
    let refused = pooled(1, "compile")
    check not refused.lease.active and not refused.queued
    check refused.diagnostic.message ==
      "lease request exceeds named-pool budget: compile " &
      "(requested 1 unit, no layer sizes this pool)"

    let answer = session.declarePools([
      NamedPoolCapWire(name: "compile", units: 2'u32)])
    check answer.pools.len == 1
    check answer.pools[0].inForce == 2'u32
    check answer.pools[0].source == "declared"
    var first = pooled(2, "compile")
    check first.lease.active
    let shown = runCli("config", "show", "--file", file)
    check "pools.compile = 2 (declared by open sessions" in shown.output

    # The operator's file wins over the declaration, by reload ...
    let set = runCli("config", "set", "pools.compile", "5", "--file", file)
    check set.code == 0
    check "pools compile=5" in set.output
    check "pinned" notin set.output
    check "pools.compile = 5 (host file)" in
      runCli("config", "show", "--file", file).output
    # ... and `unset` hands the pool back to the declaration, not to nothing.
    let unset = runCli("config", "unset", "pools.compile", "--file", file)
    check unset.code == 0
    check "pools compile=2" in unset.output

    # The declaration leaves with its session.
    first.lease.release()
    session.closeSession()
    check "pools.compile" notin runCli("config", "show", "--file",
      file).output

  when defined(posix):
    # A mode others may write is a POSIX notion; Windows' rule is a DACL's.
    test "a host file others may write is ignored, said, and not written":
      let privateOwner = bindPrivateBrokerOwnerToCaller()
      defer: restorePrivateBrokerOwner(privateOwner)
      let root = scratchRoot("writable")
      defer: removeScratchRoot(root)
      var endpointPolicy5: PrivateBrokerCallerPolicyBinding
      defer: restorePrivateBrokerPolicy(endpointPolicy5)
      let socket = rendezvousDir(root, endpointPolicy5) / "d.sock"
      let state = hostStateDir(root)
      putEnv("RUNQUOTA_SOCKET", socket)
      let file = root / "open.toml"
      writeFile(file, "schema = \"runquota.host-config.v1\"\n\n[machine]\n" &
        "cpu_milli = 1234\n")
      setFilePermissions(file, {fpUserRead, fpUserWrite, fpGroupRead,
        fpGroupWrite, fpOthersRead, fpOthersWrite})
      var daemon = startDaemon(socket, file, state)
      defer: daemon.stop()
      check ("HOST FILE IGNORED: " & file & " is ignored and the built-in " &
        "defaults are used: " & file & " may be changed by its group or " &
        "others") in daemon.startup[0]
      let reload = runCli("config", "reload")
      check reload.code == 0
      check "cpu_milli = 1234" notin reload.output
      check (file & " is ignored") in reload.output
      let edit = runCli("config", "set", "machine.cpu_milli", "2000",
        "--file", file)
      check edit.code == 1
      check "nothing written" in edit.output
      check "cpu_milli = 1234" in readFile(file)
      # A NEW file in a folder others may write: judged by its folder before
      # anything is written, the edit lock included.
      let openDir = root / "open-folder"
      createDir(openDir)
      setFilePermissions(openDir, {fpUserRead, fpUserWrite, fpUserExec,
        fpGroupRead, fpGroupWrite, fpGroupExec, fpOthersRead, fpOthersWrite,
        fpOthersExec})
      let fresh = runCli("config", "set", "machine.cpu_milli", "2000",
        "--file", openDir / "new.toml")
      check fresh.code == 1
      check (openDir / "new.toml" & " may not be made: " & openDir &
        " may be changed by its group or others") in fresh.output
      check "nothing written" in fresh.output
      check toSeq(walkDir(openDir)).len == 0
      # The same file, once only its owner may write it, is read.
      setFilePermissions(file, {fpUserRead, fpUserWrite, fpGroupRead,
        fpOthersRead})
      let again = runCli("config", "reload")
      check again.code == 0
      check "cpu_milli = 1234" in again.output

  test "a file the daemon does not read is reported as not in force":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("elsewhere")
    defer: removeScratchRoot(root)
    var endpointPolicy4: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy4)
    let socket = rendezvousDir(root, endpointPolicy4) / "d.sock"
    let state = hostStateDir(root)
    putEnv("RUNQUOTA_SOCKET", socket)
    # The daemon's own file, only the schema (a named file must exist); the
    # verb then writes another one, which the daemon does not read.
    writeFile(root / "daemon.toml", "schema = \"runquota.host-config.v1\"\n")
    var daemon = startDaemon(socket, root / "daemon.toml", state)
    defer: daemon.stop()
    let answer = runCli("config", "set", "machine.cpu_milli", "2000",
      "--file", root / "other.toml")
    check answer.code == 0
    check "not in force" in answer.output

  test "reservations are judged against the machine --machine pins":
    # `runquotad --machine local=...` pins the local machine, whose figures
    # are then the budget in force; the file's `[machine]` sizes nothing.
    # So reservations that fit the file and not the flag do not start the
    # daemon, ones that fit the flag and not the file do, and a `--machine`
    # naming another machine leaves the file's budget in force (the last
    # case is a configuration the Nix modules refuse at evaluation, because
    # this daemon refuses it at start).
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("machine-flag")
    defer: removeScratchRoot(root)
    var endpointPolicy5: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicy5)
    let socket = rendezvousDir(root, endpointPolicy5) / "d.sock"
    let state = hostStateDir(root)
    let file = root / "runquotad.toml"
    putEnv("RUNQUOTA_SOCKET", socket)

    template refusedAtStart(machine: string): string =
      ## The output of a `runquotad --machine MACHINE` that must not start. A
      ## TEMPLATE, not a proc: a `check` inside a proc does not fail the test
      ## that calls it, and this exit code is the whole point.
      let process = startProcess(daemonPath(), args = @["--socket", socket,
        "--host-config", file, "--host-identity-file", state / "host-id",
        "--ambient-sample-interval-millis", "0", "--no-write-stats",
        "--memory-pressure-source", "unavailable"] &
        pinnedCpuPressureArgs(state) & @["--machine", machine],
        options = {poStdErrToStdOut})
      var code = -1
      var output = ""
      try:
        # A daemon that started does not exit by itself: the wait ends it
        # (SIGKILL), and the exit code then is not 2.
        code = process.waitForExit(30_000)
        output = process.outputStream.readAll()
      finally:
        process.close()
      checkpoint "runquotad --machine " & machine & " -> " & $code & "\n" &
        output
      check code == 2
      output

    writeFile(file, "schema = \"runquota.host-config.v1\"\n" &
      "[machine]\ncpu_milli = 4000\n[reservation.ci]\ncpu-milli = 3000\n")
    let flagTooSmall = refusedAtStart("local=1000," & $(4'u64 * GiB))
    check "the class reservations hold 3000m CPU" in flagTooSmall

    writeFile(file, "schema = \"runquota.host-config.v1\"\n" &
      "[machine]\ncpu_milli = 4000\n[reservation.ci]\ncpu-milli = 6000\n")
    block:
      var daemon = startDaemon(socket, file, state,
        ["--machine", "local=8000," & $(4'u64 * GiB)])
      defer: daemon.stop()
    let otherMachine = refusedAtStart("x=1000,1024")
    check "the class reservations hold 6000m CPU" in otherMachine

  test "a named host file that is gone: the reload is refused and names it":
    # A rollback that removes the file `--host-config` names must not put a
    # running host on the built-in budget: the reload is refused like a file
    # that does not parse, and the budget in force stays.
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("named-gone")
    defer: removeScratchRoot(root)
    var endpointPolicyG: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicyG)
    let socket = rendezvousDir(root, endpointPolicyG) / "d.sock"
    let state = hostStateDir(root)
    let file = root / "runquotad.toml"
    writeFile(file, "schema = \"runquota.host-config.v1\"\n[machine]\n" &
      "memory_bytes = 8589934592\n")
    putEnv("RUNQUOTA_SOCKET", socket)
    var daemon = startDaemon(socket, file, state)
    defer: daemon.stop()
    var client = connect(endpointForPath(socket))
    defer: client.close()
    var one = client.registerSession("one", "1")
    var held = one.offerOne(1, "held", 6)
    check held.lease.active and not held.queued

    removeFile(file)
    let gone = runCli("config", "reload")
    check gone.code == 1
    check "runquotad did not reload" in gone.output
    check file & ": no runquota host configuration found at this path" in gone.output
    check "which --host-config names" in gone.output
    check "budget in force is unchanged" in gone.output
    # Still the file's 8 GiB: the lease stays, and a 9 GiB request is refused
    # as larger than the 8 GiB budget, not judged under the built-in one.
    check client.daemonStatus().activeLeases == 1'u32
    let over = one.offerOne(2, "over", 9)
    check not over.lease.active
    check over.diagnostic.message ==
      "lease request exceeds machine memory budget: local " &
      "(requested 9 GiB, budget 8 GiB)"
    held.lease.release()
    one.closeSession()

  test "a named host file that is missing: runquotad exits 2 with its path":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let root = scratchRoot("named-missing")
    defer: removeScratchRoot(root)
    var endpointPolicyM: PrivateBrokerCallerPolicyBinding
    defer: restorePrivateBrokerPolicy(endpointPolicyM)
    let socket = rendezvousDir(root, endpointPolicyM) / "d.sock"
    let state = hostStateDir(root)
    let file = root / "runquotad.toml"
    check not fileExists(file)
    let process = startProcess(daemonPath(), args = @["--socket", socket,
      "--host-config", file, "--host-identity-file", state / "host-id",
      "--ambient-sample-interval-millis", "0", "--no-write-stats",
      "--memory-pressure-source", "unavailable"] & pinnedCpuPressureArgs(state),
      options = {poStdErrToStdOut})
    defer: process.close()
    # A daemon that started does not exit by itself: the wait ends it
    # (SIGKILL), and the exit code then is not 2.
    let code = process.waitForExit(30_000)
    let output = process.outputStream.readAll()
    checkpoint "runquotad -> " & $code & "\n" & output
    check code == 2
    check file & ": no runquota host configuration found at this path" in output
    check "which --host-config names" in output
    check not endpointIsBound(socket)

  test "the verb never creates the host directory":
    let root = scratchRoot("unprovisioned")
    defer: removeScratchRoot(root)
    let file = root / "missing" / "runquotad.toml"
    putEnv("RUNQUOTA_SOCKET", root / "nobody.sock")
    let answer = runCli("config", "set", "machine.cpu_milli", "2000",
      "--file", file)
    check answer.code == 1
    check "does not exist" in answer.output
    check "install step" in answer.output
    check not dirExists(root / "missing")
    # A malformed key is a usage error of its own, reported before any IO.
    check runCli("config", "set", "machine.colour", "2", "--file",
      file).code == 1
    check runCli("config", "frobnicate").code == 2
