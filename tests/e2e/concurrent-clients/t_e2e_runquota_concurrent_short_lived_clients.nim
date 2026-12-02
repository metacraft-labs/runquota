## The daemon's CPU pressure input is pinned to a zero-pressure file through
## its supported `--cpu-pressure-file` override (`pinned_cpu_pressure`), so the
## result does not depend on the shared host's load.

import std/[os, osproc, unittest]

import private_broker_owner
import runquota_client
import runquota_protocol
from runquota_ipc import endpointDirectoryPermissions
import daemon_binary
import scratch_root
import host_true_command
import pinned_cpu_pressure

proc waitForDaemon(socketPath: string) =
  putEnv("RUNQUOTA_SOCKET", socketPath)
  var lastError = ""
  for _ in 0 ..< 100:
    try:
      var client = connectDefault()
      client.close()
      return
    except CatchableError as error:
      lastError = error.msg
      sleep(50)
  raise newException(OSError, "runquotad did not become ready: " & lastError)

proc readStatus(): DaemonStatusMessage =
  var client = connectDefault()
  defer: client.close()
  client.daemonStatus()

proc waitForQuietDaemon(totalFinished: uint64): DaemonStatusMessage =
  var last = DaemonStatusMessage()
  var lastError = ""
  for _ in 0 ..< 100:
    try:
      last = readStatus()
      if last.activeSessions == 0'u32 and
          last.activeLeases == 0'u32 and
          last.queuedLeases == 0'u32 and
          last.supervisorLostLeases == 0'u32 and
          last.totalFinished == totalFinished:
        return last
    except CatchableError as error:
      lastError = error.msg
    sleep(50)
  raise newException(
    OSError,
    "daemon did not settle after concurrent clients: sessions=" & $last.activeSessions &
      " leases=" & $last.activeLeases &
      " queued=" & $last.queuedLeases &
      " lost=" & $last.supervisorLostLeases &
      " total_finished=" & $last.totalFinished &
      " last_error=" & lastError
  )

suite "e2e_runquota_concurrent_short_lived_clients":
  test "real daemon accepts many concurrent short-lived acquire clients":
    let privateOwner = bindPrivateBrokerOwnerToCaller()
    defer: restorePrivateBrokerOwner(privateOwner)
    let clientCount = 32
    let socketDir = "/tmp" / ("rq-concurrent-" & $getCurrentProcessId())
    let socketPath = socketDir / "runquotad.sock"
    if dirExists(socketDir):
      removeScratchRoot(socketDir)
    createDir(socketDir)
    let endpointPolicy = bindPrivateBrokerPolicyToCaller(privateEndpointGroup(socketDir))
    defer: restorePrivateBrokerPolicy(endpointPolicy)
    # Use the declared fixture policy for this endpoint. Private broker cases
    # bind its independently inspected GID before this mode and all participants.
    setFilePermissions(socketDir, endpointDirectoryPermissions())
    check fileExists(daemonPath())
    check fileExists(cliPath())

    let daemon = startProcess(
      daemonPath(),
      args = @[
        "--socket", socketPath,
        # The host state -- identity and observation store -- in the scratch
        # directory, never the machine's: without it this daemon read and wrote
        # the host-wide store other daemons on the host are using.
        "--host-identity-file", socketPath.parentDir / "host-id",
        "--cpu-milli", "32000",
        "--memory-bytes", $(32'u64 * 1024'u64 * 1024'u64 * 1024'u64),
        "--pool", "link=2"
      ] & pinnedCpuPressureArgs(socketPath.parentDir),
      options = {poStdErrToStdOut}
    )
    try:
      waitForDaemon(socketPath)

      var clients: seq[owned(Process)] = @[]
      for i in 0 ..< clientCount:
        clients.add(startProcess(
          cliPath(),
          args = [
            "acquire",
            "--cpu", "1000",
            "--mem", "1048576",
            "--label", "short-lived-" & $i,
            "--", trueCommand()
          ],
          options = {poStdErrToStdOut}
        ))

      for i in 0 ..< clients.len:
        check clients[i].waitForExit(5000) == 0
        clients[i].close()

      let status = waitForQuietDaemon(uint64(clientCount))
      check status.totalGranted == uint64(clientCount)
      check daemon.running
    finally:
      if daemon.running:
        daemon.terminate()
        discard daemon.waitForExit(3000)
      daemon.close()
      if dirExists(socketDir):
        removeScratchRoot(socketDir)
