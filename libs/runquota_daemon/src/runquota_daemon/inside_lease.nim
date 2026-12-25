## IS A REQUEST THAT NAMES NO PARENT ASKED FROM INSIDE A RUNNING LEASE?
##
## A client that does not take sub-leases, or that lost
## `RUNQUOTA_PARENT_LEASE`, asks the host for capacity while its own ancestor
## holds a lease. It then waits behind that ancestor, and the ancestor waits
## for it. This module answers the question so the daemon can SHOW it; the
## answer never changes how a request is admitted.
##
## The walk goes UP from the requesting process (the connection's peer) by
## (pid, start stamp), and asks of each hop whether it is the CHILD of a
## running lease of the same owner, as recorded at `LeaseRunning`. Only the
## child: a lease's supervisor holding a second lease while it waits for a
## third is ordinary queueing, not a request from inside a lease's own tree.
##
## The answer is one of three, and only one. `unknown` carries its reason and
## is never read as `inside` or `not-inside`.
##
## OWNERS. Each hop's REAL uid is read before the hop is matched. Crossing a
## process of another uid does not end the walk: every chain reaches one
## (pid 1 at least), so stopping there would answer every request
## `other-owner` and none `not-inside`. It marks the rest of the walk: a match
## at or above that hop answers `other-owner`, never `inside`, so a lease is
## never attributed across owners. A chain that crosses one and matches
## nothing is `not-inside`: no lease of the requester's owner was found on it.
##
## Boundaries: it reads only the ancestors of a process that is talking to
## the daemon, `/proc/<pid>/stat` twice and `/proc/<pid>/status` once per
## hop. It
## never enumerates, waits on, signals or watches a lease's tree. It runs off
## the daemon lock, over a copy of the running leases' children.

import std/strutils
when defined(linux):
  import std/os

type
  InsideAnswerKind* = enum
    iaPending ## not decided yet; reads as `unknown` / `pending`
    iaInside
    iaNotInside
    iaUnknown

  InsideUnknownReason* = enum
    iuPending = "pending"
    iuStampUnreadable = "stamp-unreadable"
    iuReusedPid = "reused-pid"
    iuForeignPidNamespace = "foreign-pid-namespace"
    iuOtherOwner = "other-owner"
    iuHopLimit = "hop-limit"
    iuGone = "gone"

  InsideAnswer* = object
    kind*: InsideAnswerKind
    leaseId*: uint64
      ## for `iaInside`
    childProcessId*, childStartStamp*: uint64
      ## for `iaInside`: the child the walk matched, so the answer is
      ## accepted under the lock only while that lease still has it
    label*: string
      ## that lease's label, for the waiting message; filled when the
      ## answer is accepted, under the lock
    reason*: InsideUnknownReason
      ## for `iaUnknown` (and `iaPending`)

  LeaseChild* = object
    ## A running lease's child as recorded at `LeaseRunning`, copied under the
    ## daemon lock for the walk: three numbers and one flag, nothing else.
    leaseId*: uint64
    processId*: uint64
    startStamp*: uint64
    inProcess*: bool
      ## HELD IN-PROCESS: the lease's client reported itself as the child.
      ## Skipped at hop 0 only: a request its own process makes is not made
      ## from inside it, but a process it launched is in its tree.

  ProcessHop* = object
    ## What the walk reads of one process.
    found*: bool
      ## false: the pid names no process now
    parentId*: uint64
      ## 0: it has no parent
    startStamp*: uint64
      ## 0: unreadable
    userId*: uint64
    userKnown*: bool

  HopReader* = proc (processId: uint64): ProcessHop {.closure, gcsafe.}

const InsideHopLimit* = 64

proc unknownAnswer*(reason: InsideUnknownReason): InsideAnswer =
  InsideAnswer(kind: iaUnknown, reason: reason)

proc isUnknown*(answer: InsideAnswer): bool =
  ## `pending` is shown as `unknown` with that reason.
  answer.kind in {iaPending, iaUnknown}

proc shownReason*(answer: InsideAnswer): InsideUnknownReason =
  if answer.kind == iaPending: iuPending else: answer.reason

proc walkAncestors*(requester, requesterStamp: uint64; requesterUid: uint64;
                    children: openArray[LeaseChild];
                    read: HopReader): InsideAnswer =
  ## The walk itself, over any reader: the real one reads `/proc`.
  ## `requesterStamp` is the peer's start stamp as recorded at `Hello`: a
  ## requester whose stamp now differs is another process with its pid.
  if requester == 0'u64 or requesterStamp == 0'u64:
    # No peer credentials, or no stamp to tell the peer by.
    return unknownAnswer(iuStampUnreadable)
  var pid = requester
  # The stamp of the hop below; 0 at the requester.
  var childStamp = 0'u64
  # Every chain passes through processes of other owners (pid 1 at least),
  # so crossing one does not end the walk. It only means that a match ABOVE
  # the crossing is never attributed: it answers `other-owner`.
  var crossed = false
  for hop in 0 ..< InsideHopLimit:
    let seen = read(pid)
    if not seen.found:
      return unknownAnswer(iuGone)
    if seen.startStamp == 0'u64:
      return unknownAnswer(iuStampUnreadable)
    if hop == 0 and seen.startStamp != requesterStamp:
      # The pid that said `Hello` now names another process.
      return unknownAnswer(iuReusedPid)
    if hop > 0 and seen.startStamp > childStamp:
      # A parent cannot start after its child: this pid was reused.
      return unknownAnswer(iuReusedPid)
    if not seen.userKnown:
      return unknownAnswer(iuStampUnreadable)
    if seen.userId != requesterUid:
      crossed = true
    for child in children:
      if hop == 0 and child.inProcess:
        continue
      if child.processId == pid and child.startStamp != 0'u64 and
          child.startStamp == seen.startStamp:
        if crossed:
          # Never attributed across owners.
          return unknownAnswer(iuOtherOwner)
        return InsideAnswer(kind: iaInside, leaseId: child.leaseId,
          childProcessId: child.processId,
          childStartStamp: child.startStamp)
    if pid == 1'u64 or seen.parentId == 0'u64:
      return InsideAnswer(kind: iaNotInside)
    childStamp = seen.startStamp
    pid = seen.parentId
  unknownAnswer(iuHopLimit)

proc parseStatHop*(text: string): tuple[ok: bool; parentId,
    startStamp: uint64] =
  ## `ppid` (field 4) and `starttime` (field 22) of one `/proc/<pid>/stat`
  ## text. The command name is in parentheses and may hold anything, spaces
  ## and `)` included, so the fields are counted from the LAST `)`. The stamp
  ## is in the unit `child_identity` records a lease child's in (clock ticks
  ## since boot), so the two compare. A stamp of 0 is returned as read: the
  ## walk treats it as unreadable.
  let close = text.rfind(')')
  if close < 0:
    return
  let fields = text[close + 1 .. ^1].splitWhitespace()
  # fields[0] is the state (field 3), fields[1] the ppid (field 4) and
  # fields[19] the start time (field 22).
  if fields.len < 20:
    return
  try:
    result = (true, uint64(parseBiggestUInt(fields[1])),
      uint64(parseBiggestUInt(fields[19])))
  except ValueError:
    result = (false, 0'u64, 0'u64)

proc parseRealUid*(text: string): tuple[ok: bool; userId: uint64] =
  ## The REAL uid: the first of the four on the `Uid:` line of
  ## `/proc/<pid>/status` (real, effective, saved, filesystem). Not the owner
  ## of `/proc/<pid>`, which follows the effective uid and is root for a
  ## process that is not dumpable.
  for line in text.splitLines():
    if line.startsWith("Uid:"):
      let fields = line[4 .. ^1].splitWhitespace()
      if fields.len >= 1:
        try:
          return (true, uint64(parseBiggestUInt(fields[0])))
        except ValueError:
          return (false, 0'u64)
  (false, 0'u64)

when defined(linux):
  proc readHop*(processId: uint64): ProcessHop {.gcsafe.} =
    ## One hop on Linux. `ppid` and the start stamp come from ONE read of
    ## `/proc/<pid>/stat` (`parseStatHop`), the REAL uid from
    ## `/proc/<pid>/status` (`parseRealUid`). The stamp is read again after
    ## the uid: if it changed, the pid now names another process, and the hop
    ## is gone rather than another process's uid paired with this one's
    ## parent.
    if processId > uint64(high(int32)):
      return ProcessHop(found: false)
    let dir = "/proc/" & $processId
    var stat, status, again: string
    try:
      stat = readFile(dir / "stat")
      status = readFile(dir / "status")
      again = readFile(dir / "stat")
    except IOError, OSError:
      return ProcessHop(found: false)
    let first = parseStatHop(stat)
    let second = parseStatHop(again)
    if not first.ok or not second.ok or first.startStamp != second.startStamp:
      return ProcessHop(found: false)
    let uid = parseRealUid(status)
    ProcessHop(found: true, parentId: first.parentId,
      startStamp: first.startStamp, userId: uid.userId, userKnown: uid.ok)

proc insideLeaseAnswer*(requester, requesterStamp, requesterUid: uint64;
                        foreignPidNamespace: bool;
                        children: openArray[LeaseChild];
                        read: HopReader = nil): InsideAnswer =
  ## The answer for one request. A peer in another pid namespace is not
  ## walked: its pids mean nothing here. `read` is the real `/proc` reader
  ## unless a test gives its own.
  if foreignPidNamespace:
    return unknownAnswer(iuForeignPidNamespace)
  when defined(linux):
    walkAncestors(requester, requesterStamp, requesterUid, children,
      if read.isNil: HopReader(readHop) else: read)
  else:
    # The walk is built for Linux only; elsewhere no hop can be read.
    discard requester
    discard requesterStamp
    discard requesterUid
    discard children
    # A proc value cannot be discarded itself.
    discard read.isNil
    unknownAnswer(iuStampUnreadable)

proc insideLeaseJson*(answer: InsideAnswer): string =
  ## The `inside_lease` member of `runquota leases --json`.
  case answer.kind
  of iaInside:
    "{\"answer\":\"inside\",\"lease\":" & $answer.leaseId & "}"
  of iaNotInside:
    "{\"answer\":\"not-inside\"}"
  of iaPending, iaUnknown:
    "{\"answer\":\"unknown\",\"reason\":\"" & $answer.shownReason & "\"}"

proc insideLeaseSentence*(answer: InsideAnswer): string =
  ## The sentence the queue diagnostic's `detail` gains while an `inside`
  ## request waits; empty for any other answer.
  if answer.kind != iaInside:
    return ""
  "this request comes from inside lease " & $answer.leaseId & " (\"" &
    answer.label & "\") and names no parent, so it waits for capacity its " &
    "own ancestor holds; run a client that takes sub-leases (reprobuild " &
    "6541cd10e or later), or keep RUNQUOTA_PARENT_LEASE in its environment"
