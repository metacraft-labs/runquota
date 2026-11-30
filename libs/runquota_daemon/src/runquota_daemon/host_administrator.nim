## Who is a HOST ADMINISTRATOR to the daemon, from peer credentials.
##
## One host-wide daemon holds every user's leases, sessions and recorded
## executions. A participant may widen a read to the whole host, but then
## receives aggregates only: another owner's execution rows, extension rows,
## exports, sessions and groups go only to that owner or to a host
## administrator. The administrator is recognised from the connection's peer
## credentials, never from anything the client states:
##
## * POSIX: root (uid 0) and the daemon's own account;
## * Windows: LocalSystem (``S-1-5-18``), the daemon's own account, and a
##   process whose token had ``BUILTIN\Administrators`` enabled when the
##   connection was accepted -- an elevated administrator. A filtered
##   token carries the group as deny-only and does not count.
##
## A peer whose credentials the transport could not report is never one.

when defined(posix):
  import std/posix

import std/options

import runquota_ipc

const LocalSystemSid* = "S-1-5-18"

proc peerIsHostAdministrator*(peer: PeerIdentity;
                              daemonOwnerId: int64): bool =
  if peer.kind == peerIdentityUnavailable:
    return false
  when defined(windows):
    if peer.sid == LocalSystemSid:
      return true
    let owner = ownerIdOf(peer)
    if owner.isSome and owner.get == daemonOwnerId:
      return true
    # Read at accept, from the same token as the SID (`runquota_ipc`
    # `readPeerSidFromHandle`): never by re-opening a pid that may since
    # name another process.
    peer.elevatedAdministrator
  else:
    peer.userId == 0'u64 or int64(peer.userId) == daemonOwnerId

proc daemonOwnerId*(): int64 =
  ## The daemon's own owner id, as ``peerIsHostAdministrator`` compares it.
  when defined(posix): int64(getuid())
  else: currentProcessOwnerId().get(-1'i64)

type
  Viewer* = object
    ## Who is reading an inspection or pressure answer: the caller's owner
    ## id (none when the transport reported no credentials) and whether it
    ## is a host administrator.
    owner*: Option[int64]
    administrator*: bool

proc viewerOf*(peer: PeerIdentity; daemonOwnerId: int64): Viewer =
  Viewer(owner: ownerIdOf(peer),
    administrator: peer.peerIsHostAdministrator(daemonOwnerId))

proc sees*(viewer: Viewer; owner: Option[int64]): bool =
  ## Whether ``viewer`` may see the identifying details (names, labels,
  ## process ids, session ids) of something ``owner`` owns. Anybody else
  ## sees it by capacity only. An owner the daemon could not identify is
  ## nobody's, so only an administrator sees its details.
  viewer.administrator or
    (owner.isSome and viewer.owner.isSome and owner.get == viewer.owner.get)
