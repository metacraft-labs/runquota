## A library client for `t_participant_reads_aggregates_only`, run AS A NIX
## BUILD USER (a real second uid) where the shipped CLI has no verb for what
## the test needs:
##
## * `participant_client inspect <subject>` prints the daemon's inspection
##   JSON for `subject` (`estimates` has no CLI verb);
## * `participant_client declare-pool <name> <units> <marker> <release>
##   <session>` opens a session named `session` (the CLI's sessions carry
##   fixed names, so no CLI run can teach an estimate under a name of its
##   own), finishes one lease of command `rqpr/a-taught` with a measured peak
##   so the daemon learns a row under that name, declares pool `name` with
##   `units` (`DeclarePools`, which no CLI verb sends), takes a lease that
##   demands one unit of it (no CLI verb names a pool either), writes
##   `marker`, and keeps the session -- and so the declaration and the lease
##   -- open until `release` exists (at most 15 minutes).
##
## The endpoint is `RUNQUOTA_SOCKET`, with the endpoint trust the test exports.
## Exit status: 0 on success, 1 when the daemon refused or was unreachable
## (the reason on stderr), 2 on a usage error.

import std/[os, strutils]

import runquota_client
import runquota_core
import runquota_protocol

proc inspect(subject: string): int =
  var client = runquota_client.connectDefault()
  defer: client.close()
  echo client.inspectionJson(subject)
  0

proc declarePool(name: string; units: uint32;
                 marker, release, sessionName: string): int =
  var client = runquota_client.connectDefault()
  defer: client.close()
  var session = client.registerSession(sessionName, "0.1.0")
  var taught = resourceRequest("rqpr-a-taught", milliCpu(100),
    bytes(16'u64 * 1024'u64 * 1024'u64))
  taught.commandStatsId = "rqpr/a-taught"
  var taughtLease = session.requestLease(taught)
  taughtLease.markStarting()
  taughtLease.markRunning(childProcessId = uint64(getCurrentProcessId()))
  taughtLease.finish(peakMemoryBytes = 8'u64 * 1024'u64 * 1024'u64,
    processCount = 1'u32)
  taughtLease.release()
  let answer = session.declarePools([NamedPoolCapWire(name: name,
    units: units)])
  var request = resourceRequest("rqpr-pool-lease", milliCpu(100),
    bytes(16'u64 * 1024'u64 * 1024'u64))
  request.resources.namedPools.add(namedPoolDemand(name, 1'u32))
  var lease = session.requestLease(request)
  writeFile(marker, $answer.pools.len & "\n")
  for _ in 0 ..< 15 * 60 * 10:
    if fileExists(release):
      break
    sleep(100)
  lease.release()
  session.closeSession()
  0

proc exportOnce(): int =
  ## `ExportSince`, the fleet shipper's request: answered only to a host
  ## administrator. Prints the answer's range; a refusal goes to stderr
  ## through ``main``.
  var client = runquota_client.connectDefault()
  defer: client.close()
  let answer = client.exportSince()
  echo "exported ", answer.firstSeq, "..", answer.lastSeq
  0

proc main(): int =
  let args = commandLineParams()
  try:
    if args.len == 2 and args[0] == "inspect":
      return inspect(args[1])
    if args.len == 1 and args[0] == "export":
      return exportOnce()
    if args.len == 6 and args[0] == "declare-pool":
      return declarePool(args[1], uint32(parseUInt(args[2])), args[3],
        args[4], args[5])
  except CatchableError as error:
    stderr.writeLine("participant_client: " & error.msg)
    return 1
  stderr.writeLine("usage: participant_client inspect SUBJECT | export | " &
    "declare-pool NAME UNITS MARKER RELEASE SESSION")
  2

when isMainModule:
  quit(main())
