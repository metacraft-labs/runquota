## A library client for `t_participant_reads_aggregates_only`, run AS A NIX
## BUILD USER (a real second uid) where the shipped CLI has no verb for what
## the test needs:
##
## * `participant_client inspect <subject>` prints the daemon's inspection
##   JSON for `subject` (`estimates` has no CLI verb);
## * `participant_client declare-pool <name> <units> <marker> <release>`
##   opens a session, declares pool `name` with `units` (`DeclarePools`, which
##   no CLI verb sends), takes a lease that demands one unit of it (no CLI
##   verb names a pool either), writes `marker`, and keeps the session -- and
##   so the declaration and the lease -- open until `release` exists (at most
##   15 minutes).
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

proc declarePool(name: string; units: uint32; marker, release: string): int =
  var client = runquota_client.connectDefault()
  defer: client.close()
  var session = client.registerSession("rqpr pool declarer", "0.1.0")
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

proc main(): int =
  let args = commandLineParams()
  try:
    if args.len == 2 and args[0] == "inspect":
      return inspect(args[1])
    if args.len == 5 and args[0] == "declare-pool":
      return declarePool(args[1], uint32(parseUInt(args[2])), args[3],
        args[4])
  except CatchableError as error:
    stderr.writeLine("participant_client: " & error.msg)
    return 1
  stderr.writeLine("usage: participant_client inspect SUBJECT | " &
    "declare-pool NAME UNITS MARKER RELEASE")
  2

when isMainModule:
  quit(main())
