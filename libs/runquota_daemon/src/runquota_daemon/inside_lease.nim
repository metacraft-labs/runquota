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
## Boundaries: it reads only the ancestors of a process that is talking to
## the daemon, one `/proc/<pid>/stat` and one `stat(/proc/<pid>)` per hop. It
## never enumerates, waits on, signals or watches a lease's tree. It runs off
## the daemon lock, over a copy of the running leases' children.

when defined(linux):
  import std/[os, posix, strutils]
  import ./child_identity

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
    label*: string
      ## that lease's label, for the waiting message
    reason*: InsideUnknownReason
      ## for `iaUnknown` (and `iaPending`)

  LeaseChild* = object
    ## A running lease's child as recorded at `LeaseRunning`, copied under the
    ## daemon lock for the walk.
    leaseId*: uint64
    processId*: uint64
    startStamp*: uint64
    label*: string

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

proc walkAncestors*(requester: uint64; requesterUid: uint64;
                    children: openArray[LeaseChild];
                    read: HopReader): InsideAnswer =
  ## The walk itself, over any reader: the real one reads `/proc`.
  if requester == 0'u64:
    # No peer credentials: nothing to walk from.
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
    if hop > 0 and seen.startStamp > childStamp:
      # A parent cannot start after its child: this pid was reused.
      return unknownAnswer(iuReusedPid)
    if not seen.userKnown:
      return unknownAnswer(iuStampUnreadable)
    if seen.userId != requesterUid:
      crossed = true
    for child in children:
      if child.processId == pid and child.startStamp != 0'u64 and
          child.startStamp == seen.startStamp:
        if crossed:
          # Never attributed across owners.
          return unknownAnswer(iuOtherOwner)
        return InsideAnswer(kind: iaInside, leaseId: child.leaseId,
          label: child.label)
    if pid == 1'u64 or seen.parentId == 0'u64:
      return InsideAnswer(kind: iaNotInside)
    childStamp = seen.startStamp
    pid = seen.parentId
  unknownAnswer(iuHopLimit)

when defined(linux):
  proc readHop*(processId: uint64): ProcessHop {.gcsafe.} =
    ## One hop on Linux: `ppid` (field 4) of `/proc/<pid>/stat`, the start
    ## stamp as `child_identity` reads it, and the owner of `/proc/<pid>`.
    if processId > uint64(high(int32)):
      return ProcessHop(found: false)
    let dir = "/proc/" & $processId
    var text = ""
    try:
      text = readFile(dir / "stat")
    except IOError, OSError:
      return ProcessHop(found: false)
    # The command name is in parentheses and may hold anything, so the
    # fields are counted from the LAST `)`.
    let close = text.rfind(')')
    if close < 0:
      return ProcessHop(found: false)
    let fields = text[close + 1 .. ^1].splitWhitespace()
    # fields[0] is the state (field 3), fields[1] the ppid (field 4).
    if fields.len < 2:
      return ProcessHop(found: false)
    var parent = 0'u64
    try:
      parent = uint64(parseBiggestUInt(fields[1]))
    except ValueError:
      return ProcessHop(found: false)
    var info: Stat
    let userKnown = stat(dir.cstring, info) == 0
    ProcessHop(found: true, parentId: parent,
      startStamp: processStartStamp(processId),
      userId: (if userKnown: uint64(info.st_uid) else: 0'u64),
      userKnown: userKnown)

proc insideLeaseAnswer*(requester, requesterUid: uint64;
                        foreignPidNamespace: bool;
                        children: openArray[LeaseChild]): InsideAnswer =
  ## The answer for one request. A peer in another pid namespace is not
  ## walked: its pids mean nothing here.
  if foreignPidNamespace:
    return unknownAnswer(iuForeignPidNamespace)
  when defined(linux):
    walkAncestors(requester, requesterUid, children, readHop)
  else:
    # The walk is built for Linux only; elsewhere no hop can be read.
    discard requester
    discard requesterUid
    discard children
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
