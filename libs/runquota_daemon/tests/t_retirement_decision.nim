## Who may retire a daemon, and when a request leaves it running.
##
## WHY THIS EXISTS. A daemon from a replaced install kept serving the new one
## because nothing could ask it to make way
## (reprobuild-specs/RunQuota-Host-Configuration.md, "A daemon from another
## build makes way"). `RetireDaemon` is that request, and ending the process
## is what it does, so the decision table matters as much as the mechanism:
##
## * a peer that is not the daemon's own principal is REFUSED, and so is one
##   whose credentials the transport could not report -- on a host-wide
##   endpoint either would let anyone end the coordinator for everyone;
## * a request naming the image the daemon runs leaves it CURRENT;
## * any other image, or none (`runquota daemon stop`), RETIRES it -- and so
##   does a daemon that could not digest itself, which cannot show it is the
##   build the client would start;
## * but a HANDOVER (a request naming another image) to a BUSY daemon -- one
##   with another client connection open -- is DECLINED for a client at
##   `DeclinedRetirementMinor`, and REFUSED for an older one, which cannot
##   decode `declined` and already joins a daemon that refuses. Either way the
##   daemon is NOT marked retiring. Two current images of one user used to
##   retire each other's daemon in turn (reprobuild-pm
##   `issues/2026-12-03-two-current-runquota-images-retire-each-others-per-user-daemon.md`).
##   An operator's stop (no digest) of a busy daemon still retires it.
##
## Remove the owner comparison from `retirementAnswer` and the refusal cases
## fail; drop the digest comparison and the "current" case does; drop the
## busy check and the declined and refused-busy cases do.
##
## NO MOCKS. The decision proc `handleRequest` calls, on a daemon value and
## on peer identities built the way the transport builds them from this
## process's real credentials. The mechanism -- draining, the refusal of new
## connections, the exit -- is driven against a real `runquotad` by
## `tests/integration/t_daemon_retirement.nim`.

import std/[options, os, strutils, unittest]

import runquota_daemon {.all.}
import runquota_ipc
import runquota_protocol

proc selfPeer(): PeerIdentity =
  ## This process as the transport would report it.
  let principal = currentProcessPrincipal()
  doAssert principal.isSome, "this process's own principal is unreadable"
  case principal.get.kind
  of opkSid:
    PeerIdentity(kind: peerIdentityUser, sid: principal.get.principal)
  of opkUid:
    PeerIdentity(kind: peerIdentityUser, userId: uint64(principal.get.ownerId))

proc otherPeer(): PeerIdentity =
  ## A different principal of the same kind.
  result = selfPeer()
  if result.sid.len > 0:
    result.sid = result.sid & "1"
  else:
    result.userId = result.userId + 1'u64

const
  RunningImage = "sha256:" &
    "1111111111111111111111111111111111111111111111111111111111111111"
  OtherImage = "sha256:" &
    "2222222222222222222222222222222222222222222222222222222222222222"

suite "RetireDaemon decision":

  test "a request naming the running image leaves the daemon current":
    let daemon = RunQuotaDaemon(imageDigest: RunningImage)
    let answer = daemon.retirementAnswer(selfPeer(),
      RetireDaemonMessage(expectedImageDigest: RunningImage))
    check answer.decision == retirementCurrent
    check answer.daemonImageDigest == RunningImage
    check answer.daemonProcessId == uint64(getCurrentProcessId())

  test "a request naming another image retires the daemon":
    let daemon = RunQuotaDaemon(imageDigest: RunningImage)
    let answer = daemon.retirementAnswer(selfPeer(),
      RetireDaemonMessage(expectedImageDigest: OtherImage))
    check answer.decision == retirementRetiring
    check answer.daemonImageDigest == RunningImage
    # No connection reached it over an endpoint here, so none is "other".
    check answer.otherConnections == 0'u32
    check answer.detail == "exits when this connection closes"

  test "an unconditional request retires the daemon whatever it runs":
    let daemon = RunQuotaDaemon(imageDigest: RunningImage)
    let answer = daemon.retirementAnswer(selfPeer(), RetireDaemonMessage())
    check answer.decision == retirementRetiring

  test "a daemon that could not digest itself retires":
    let daemon = RunQuotaDaemon(imageDigest: "")
    let answer = daemon.retirementAnswer(selfPeer(),
      RetireDaemonMessage(expectedImageDigest: OtherImage))
    check answer.decision == retirementRetiring
    check answer.daemonImageDigest == ""

  test "another principal is refused":
    let daemon = RunQuotaDaemon(imageDigest: RunningImage)
    let answer = daemon.retirementAnswer(otherPeer(),
      RetireDaemonMessage(expectedImageDigest: OtherImage))
    check answer.decision == retirementRefused
    check answer.detail ==
      "only the principal this runquotad runs as may retire it"

  # THE BUSY CASES. `retirementAnswer` reads the open-connection count the
  # accept loop keeps; two admissions stand for the requester's connection
  # and one other client's. Each case resets the module's retirement state
  # before and after, so no case inherits another's.

  test "a handover to a busy daemon is declined and does not retire it":
    resetRetirementState()
    defer: resetRetirementState()
    check admitConnection()
    check admitConnection()
    let daemon = RunQuotaDaemon(imageDigest: RunningImage)
    let answer = daemon.retirementAnswer(selfPeer(),
      RetireDaemonMessage(expectedImageDigest: OtherImage),
      DeclinedRetirementMinor)
    check answer.decision == retirementDeclined
    check answer.otherConnections == 1'u32
    check not retirementRequested

  test "an older client's handover to a busy daemon is refused, not retired":
    resetRetirementState()
    defer: resetRetirementState()
    check admitConnection()
    check admitConnection()
    let daemon = RunQuotaDaemon(imageDigest: RunningImage)
    let answer = daemon.retirementAnswer(selfPeer(),
      RetireDaemonMessage(expectedImageDigest: OtherImage),
      DeclinedRetirementMinor - 1'u16)
    check answer.decision == retirementRefused
    check "busy" in answer.detail
    check not retirementRequested

  test "a handover to an idle daemon still retires it":
    resetRetirementState()
    defer: resetRetirementState()
    check admitConnection()   # the requester's own connection, and no other
    let daemon = RunQuotaDaemon(imageDigest: RunningImage)
    let answer = daemon.retirementAnswer(selfPeer(),
      RetireDaemonMessage(expectedImageDigest: OtherImage),
      DeclinedRetirementMinor)
    check answer.decision == retirementRetiring
    check answer.otherConnections == 0'u32
    check retirementRequested

  test "an operator's stop of a busy daemon still retires it":
    resetRetirementState()
    defer: resetRetirementState()
    check admitConnection()
    check admitConnection()
    let daemon = RunQuotaDaemon(imageDigest: RunningImage)
    let answer = daemon.retirementAnswer(selfPeer(), RetireDaemonMessage(),
      DeclinedRetirementMinor)
    check answer.decision == retirementRetiring
    check answer.otherConnections == 1'u32
    check retirementRequested

  test "a peer whose credentials are unavailable is refused":
    let daemon = RunQuotaDaemon(imageDigest: RunningImage)
    let answer = daemon.retirementAnswer(
      PeerIdentity(kind: peerIdentityUnavailable), RetireDaemonMessage())
    check answer.decision == retirementRefused
    check answer.detail ==
      "only the principal this runquotad runs as may retire it " &
        "(the peer's credentials are unavailable)"
