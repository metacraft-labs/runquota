## The daemon's record of WHO its peers are: the owner ledger.
##
## Every connection's peer credentials name a principal -- a uid, or on
## Windows a token user SID -- and its owner id (``runquota_core/owner_id``)
## is what ``executions.owner_uid`` records. The store keeps one ``users``
## row per owner (schema version 6); this module decides, per Hello, whether
## that row must be written, refreshed, or refused:
##
## * **First sighting** of a principal: its row is written, name and all.
## * **A rename**: the principal is known and the name it resolves to now
##   differs from the one last written. The row's name is refreshed and
##   stamped; ``owner_uid`` never changes.
## * **An unresolvable name** (a deleted account, an unreachable domain):
##   nothing is written, so the last known name is kept.
## * **A collision**: the owner id is already held by a DIFFERENT principal.
##   The Hello is refused, because serving it would put two accounts in one
##   scope. The ledger is seeded from the store at startup, so a collision
##   with an owner an earlier daemon recorded is refused the same way.
## * **An owner first seen while capture is off** -- the daemon's store still
##   being verified, the commonest case -- is remembered UNRECORDED, with the
##   name it resolved to. Its row is owed, not forgotten: ``pending`` hands
##   it out when capture comes on (``installCapture``) and again ahead of any
##   row that names the owner, so a connection opened before capture and
##   used after it does not have every execution it finishes refused by
##   ``executions_owner_is_a_user``.
##
## THE NAME IS RESOLVED BEFORE THE DAEMON LOCK, by ``observePeerOwner``,
## because resolution can block (NSS/LDAP, a domain controller) and the lock
## is the one every lease decision waits behind. The resolver is a parameter
## so a test can change its answer -- which is how a rename is exercised
## without renaming a real account.
##
## Nothing here reads anything the client declared: the principal comes from
## ``PeerIdentity``, which ``runquota_ipc`` fills from the kernel (a Unix
## socket) or from the peer process's token (a named pipe).

import std/[options, sequtils, sets, tables]

import runquota_ipc
import runquota_observation_store

const DefaultOwnerReadRetryMillis* = 30_000'i64
  ## The least time between two reads of an owner table that failed. A Hello
  ## may ask for a retry but never shortens this, so no client can make the
  ## daemon read without end.

type
  KnownOwner* = object
    principal*: OwnerPrincipal
    name*: Option[string]
      ## The name last written for this owner.
    recorded*: bool
      ## Its ``users`` row is known to be committed or queued.
    observedName*: Option[string]
      ## The name the principal resolved to at its latest Hello, kept
      ## whether or not anything was written. It is what an UNRECORDED
      ## owner's row is written with once capture can write it.

  OwnerLedger* = object
    known*: Table[int64, KnownOwner]
    collisionsRefused*: uint64
      ## Hellos refused because their owner id already belonged to a
      ## different principal. A 62-bit hash makes this vanishingly rare; the
      ## count is what makes "it never happened" checkable.
    records*: uint64
      ## ``users`` upserts handed out: first sightings plus renames.
    unread*: bool
      ## THE OWNER TABLE COULD NOT BE READ, so this ledger does not know who
      ## holds which id. Until a read works (``recover``): every owner is
      ## unrecorded, no ``users`` row is written, and no row that names an
      ## owner is queued (``mayRecord``) -- a known owner's included, because
      ## without the read a known owner cannot be told from a different
      ## principal on its id.
    unreadFailure*: ReadFailure
      ## Why, as a kind; status shows this and never the database's text.
    rowsDropped*: uint64
      ## Rows that named an owner and were dropped because the ledger was
      ## unread (``dropForUnread``).
    readRetries*: uint64
      ## Reads of the owner table tried after the first one failed.
    lastReadAttemptMillis*: int64
      ## On the MONOTONIC clock (the daemon's ``monoMillis``), so a wall
      ## clock stepped back or forward neither stops retries nor makes them
      ## come sooner.
    readInFlight*: bool
      ## A retry is running (``beginRetry`` .. ``finishRetry``): one at a
      ## time.
    refusedPrincipals*: HashSet[string]
      ## Principals that a read after an unread spell showed to collide with
      ## the stored holder of their id. Each is refused at its next request
      ## (``isRefused``); leases it already holds run to their end.
    unreadAlternates*: Table[int64, seq[OwnerPrincipal]]
      ## Principals seen on an id WHILE UNREAD after another principal was
      ## seen on it. Without the table neither sighting outranks the other,
      ## so neither is refused at its Hello; the read decides
      ## (``finishRetry``): a principal the table does not name for the id is
      ## refused. With no row for the id the first sighting keeps it, as it
      ## would have outside an unread spell.

  OwnerDecision* = object
    refusal*: string
      ## Non-empty: refuse the Hello with this text.
    statement*: string
      ## Non-empty: queue this ``users`` upsert, then ``confirm`` it.

proc toStoreKind*(kind: OwnerPrincipalKind): PrincipalKind =
  case kind
  of opkUid: pkUid
  of opkSid: pkSid

proc toIpcKind*(kind: PrincipalKind): OwnerPrincipalKind =
  case kind
  of pkUid: opkUid
  of pkSid: opkSid

proc initOwnerLedger*(): OwnerLedger =
  OwnerLedger(known: initTable[int64, KnownOwner](), collisionsRefused: 0,
    records: 0, unread: false, unreadFailure: rfNone,
    refusedPrincipals: initHashSet[string](),
    unreadAlternates: initTable[int64, seq[OwnerPrincipal]]())

proc principalKey(principal: OwnerPrincipal): string =
  $principal.kind & ":" & principal.principal

proc markUnread*(ledger: var OwnerLedger; failure: ReadFailure;
                 atMonoMillis: int64) =
  ## The owner table could not be read; see ``unread``. Every owner already
  ## known becomes unrecorded: nothing about who holds an id is trusted
  ## until a read has worked.
  ledger.unread = true
  ledger.unreadFailure = failure
  ledger.lastReadAttemptMillis = atMonoMillis
  for ownerId in toSeq(ledger.known.keys):
    ledger.known[ownerId].recorded = false

proc mayRecord*(ledger: OwnerLedger): bool =
  ## Whether a row that names an owner may be queued at all.
  not ledger.unread

proc dropForUnread*(ledger: var OwnerLedger) =
  ## A row that named an owner was dropped because the ledger is unread.
  inc ledger.rowsDropped

proc retryDue*(ledger: OwnerLedger; atMonoMillis, intervalMillis: int64): bool =
  ## Whether a read of the owner table may start now: the ledger is unread,
  ## no read is running, and ``intervalMillis`` have passed since the last
  ## (at exactly ``intervalMillis`` it may). Monotonic milliseconds.
  ledger.unread and not ledger.readInFlight and
    atMonoMillis - ledger.lastReadAttemptMillis >= intervalMillis

proc beginRetry*(ledger: var OwnerLedger; atMonoMillis: int64) =
  ## Claims the one retry; call only when ``retryDue``.
  ledger.readInFlight = true
  ledger.lastReadAttemptMillis = atMonoMillis
  inc ledger.readRetries

proc isRefused*(ledger: OwnerLedger; principal: OwnerPrincipal): bool =
  ## A principal a read showed to collide (see ``refusedPrincipals``).
  principalKey(principal) in ledger.refusedPrincipals

proc seed*(ledger: var OwnerLedger; rows: openArray[UserRow]) =
  ## Loads what the store already knows, once, at startup.
  ##
  ## An owner this daemon has ALREADY SEEN, unrecorded, before the store was
  ## installed keeps the name it resolved to then: when that differs from the
  ## stored one it is a rename, and the owner stays unrecorded so ``pending``
  ## writes it. A stored row naming a different principal under the same id
  ## replaces the unrecorded sighting -- the stored principal is the one
  ## every later Hello is judged against (``docs/database.md``, "When the
  ## endpoint appears").
  for row in rows:
    let principal = OwnerPrincipal(ownerId: row.ownerUid,
      kind: toIpcKind(row.principalKind), principal: row.principal)
    var entry = KnownOwner(principal: principal, name: row.name,
      recorded: true, observedName: row.name)
    if ledger.known.hasKey(row.ownerUid):
      let seen = ledger.known[row.ownerUid]
      if not seen.recorded and seen.principal.kind == principal.kind and
          seen.principal.principal == principal.principal and
          seen.observedName.isSome:
        entry.observedName = seen.observedName
        entry.recorded = seen.observedName == row.name
    ledger.known[row.ownerUid] = entry

proc observePeerOwner*(peer: PeerIdentity;
                       resolve: OwnerNameResolver = resolveOwnerName):
    tuple[principal: Option[OwnerPrincipal]; name: Option[string]] =
  ## The principal a peer's credentials name, and its display name as
  ## ``resolve`` answers it now. Call it WITHOUT the daemon lock.
  result.principal = ownerPrincipalOf(peer)
  result.name = none(string)
  if result.principal.isSome:
    result.name = resolve(result.principal.get)

proc decide*(ledger: var OwnerLedger; principal: OwnerPrincipal;
             name: Option[string]; atUnixMillis: int64;
             captureEnabled: bool): OwnerDecision =
  ## What a Hello from ``principal`` requires. See the module header.
  result = OwnerDecision(refusal: "", statement: "")
  if ledger.isRefused(principal):
    result.refusal = "owner id " & $principal.ownerId &
      " is held by another principal in the owner table; refusing " &
      $principal.kind & " " & principal.principal &
      " rather than let two accounts share one scope"
    return
  let present = ledger.known.hasKey(principal.ownerId)
  let known =
    if present: ledger.known[principal.ownerId]
    else: KnownOwner(principal: principal, name: none(string),
      recorded: false)
  let other = present and (known.principal.kind != principal.kind or
    known.principal.principal != principal.principal)
  if other and ledger.unread:
    # WHILE UNREAD NO SIGHTING OUTRANKS ANOTHER: the first Hello on an id
    # must not lock out the principal the table will name. Both are served,
    # nothing is written for either, and the read decides
    # (``unreadAlternates``, ``finishRetry``).
    var alternates = ledger.unreadAlternates.getOrDefault(principal.ownerId)
    if not alternates.anyIt(principalKey(it) == principalKey(principal)):
      alternates.add(principal)
    ledger.unreadAlternates[principal.ownerId] = alternates
    return
  if other:
    inc ledger.collisionsRefused
    result.refusal = "owner id " & $principal.ownerId &
      " is already held by " & $known.principal.kind & " " &
      known.principal.principal & "; refusing " & $principal.kind & " " &
      principal.principal & " rather than let two accounts share one scope"
    return
  # Remembered even while capture is off, so a collision is refused on
  # the same terms whether or not anything is being recorded -- and with
  # the name it resolved to, so the row owed for it can be written later.
  var remembered = known
  if name.isSome:
    remembered.observedName = name
  ledger.known[principal.ownerId] = remembered
  if not captureEnabled or ledger.unread:
    # Unread: remembered with its name, UNRECORDED, and nothing is written;
    # ``recover`` decides it once the table has been read.
    return
  let renamed = name.isSome and known.name != name
  if known.recorded and not renamed:
    return
  result.statement = userUpsertStatement(principal.ownerId,
    toStoreKind(principal.kind), principal.principal, name, atUnixMillis)

proc confirm*(ledger: var OwnerLedger; principal: OwnerPrincipal;
              name: Option[string]) =
  ## The statement ``decide`` handed out has been queued. A name that did
  ## not resolve does not replace a known one -- the same rule the upsert
  ## itself applies.
  var entry = ledger.known.getOrDefault(principal.ownerId,
    KnownOwner(principal: principal, name: none(string), recorded: false))
  entry.principal = principal
  entry.recorded = true
  if name.isSome:
    entry.name = name
    entry.observedName = name
  ledger.known[principal.ownerId] = entry
  inc ledger.records

proc unconfirm*(ledger: var OwnerLedger; ownerId: int64) =
  ## The upsert ``confirm`` counted was never committed: the writer gave it
  ## up (``takeAbandonedOwners``). The owner is owed its row again, which
  ## ``pending`` then hands out ahead of its next row.
  if ledger.known.hasKey(ownerId):
    ledger.known[ownerId].recorded = false

proc pending*(ledger: OwnerLedger; ownerId: int64; atUnixMillis: int64):
    tuple[principal: OwnerPrincipal; name: Option[string]; statement: string] =
  ## The ``users`` upsert still owed for ``ownerId``: a known owner whose row
  ## is not yet committed or queued -- first seen while capture was off, or
  ## whose upsert the writer refused at the door. ``statement`` is empty when
  ## nothing is owed (recorded, or an owner this ledger never saw). Queue it,
  ## then ``confirm`` it, exactly like a ``decide`` statement.
  result.statement = ""
  if ledger.unread or not ledger.known.hasKey(ownerId):
    return
  let entry = ledger.known[ownerId]
  if entry.recorded:
    return
  result.principal = entry.principal
  result.name = entry.observedName
  result.statement = userUpsertStatement(ownerId,
    toStoreKind(entry.principal.kind), entry.principal.principal,
    entry.observedName, atUnixMillis)

proc unrecorded*(ledger: OwnerLedger): seq[int64] =
  ## Every known owner whose ``users`` row is still owed (see ``pending``).
  for ownerId, entry in ledger.known.pairs:
    if not entry.recorded:
      result.add(ownerId)

proc finishRetry*(ledger: var OwnerLedger; read: UsersRead) =
  ## The end of a read ``beginRetry`` claimed. A failed read leaves the
  ## ledger unread (its kind updated). A read that worked RECOVERS it:
  ## every owner remembered meanwhile is checked against the table as at its
  ## Hello. One whose id the table gives to another principal is refused
  ## from now on (``refusedPrincipals``) and counted; nothing is written
  ## for it, and the stored principal is the one kept. Every other owner
  ## stays unrecorded, so its row is owed and ``pending`` hands it out
  ## ahead of its next row.
  ledger.readInFlight = false
  if not read.ok:
    ledger.unreadFailure = read.failure
    return
  var stored = initTable[int64, UserRow]()
  for row in read.rows:
    stored[row.ownerUid] = row
  # THE ALTERNATES FIRST, against the holder the table names, or with no
  # row against the first sighting, while that is still known.
  for ownerId, alternates in ledger.unreadAlternates.pairs:
    let holder =
      if stored.hasKey(ownerId):
        principalKey(OwnerPrincipal(ownerId: ownerId,
          kind: toIpcKind(stored[ownerId].principalKind),
          principal: stored[ownerId].principal))
      elif ledger.known.hasKey(ownerId):
        principalKey(ledger.known[ownerId].principal)
      else: ""
    for alternate in alternates:
      if principalKey(alternate) != holder:
        ledger.refusedPrincipals.incl(principalKey(alternate))
        inc ledger.collisionsRefused
  ledger.unreadAlternates.clear()
  for ownerId in toSeq(ledger.known.keys):
    let seen = ledger.known[ownerId]
    if stored.hasKey(ownerId):
      let row = stored[ownerId]
      if toIpcKind(row.principalKind) != seen.principal.kind or
          row.principal != seen.principal.principal:
        ledger.refusedPrincipals.incl(principalKey(seen.principal))
        inc ledger.collisionsRefused
        ledger.known.del(ownerId)
  ledger.unread = false
  ledger.unreadFailure = rfNone
  ledger.seed(read.rows)
