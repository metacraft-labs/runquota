## The order in which RunQuota tries queued lease requests.
##
## A host-wide daemon serves several sessions at once, and when they all want
## CPU it has to decide who goes first. The discipline, in the order it is
## applied:
##
## 1. **Between owners: dominant-resource fairness** (`ShareBetweenUsers`
##    `sbuDrf`, the default). The owner (a uid, read from peer credentials)
##    whose granted leases hold the smallest share of the host -- the larger
##    of its CPU share and its memory share -- goes first. Capacity an owner
##    does not want is lent to the others, and nothing granted is ever
##    revoked; this only decides who is offered the next free capacity.
##    With `sbuNone` there is no division: the next owner served is the one
##    whose next request goes first under the configured order WITHOUT the
##    owner-set keys (`priority`, `cache-deadline`) -- see `crossOwnerOrder`.
## 2. **Within one owner's share, the configured order**
##    (`AdmissionPolicy.order`),
##    a list of `AdmissionKey`s applied in turn, each consulted only where
##    the ones before it tie. The default is `DefaultAdmissionOrder`:
##
##    * `starvation` -- a request that has waited at least
##      `AdmissionPolicy.maxWaitMillis` goes before the requests the keys
##      after it would rank. Where the order also lists `priority`, the
##      starved requests of one owner go in the order *Among starved
##      requests* below; otherwise oldest first. The caller HOLDS capacity
##      for it:
##      the first starved request a pass cannot grant becomes the held
##      request, capacity released while it is held goes to it, and a
##      request behind it is granted only within what does not delay it
##      (the daemon's backfill allowance and room, `fitsBackfillRoom`). (A
##      request stopped by something freed capacity does not cure, such as
##      memory pressure, is passed over instead; that is the caller's
##      decision.) Left out of the order, no request is starved and nothing
##      is held.
##    * `priority` -- the group's priority, higher first;
##    * `cache-deadline` -- the group's prompt-cache deadline, earliest
##      first; a group with no deadline sorts after every group with one;
##    * `fair-share` -- the group's decayed CPU figure, smaller first
##      (`fairShareFigure`), so busy groups converge on equal shares;
##    * `arrival` -- the group that became busy first, and within one group
##      the request's own priority class and its arrival.
##
##    Every order ends with `arrival`, listed or not, so it is total.
##
##    AMONG STARVED REQUESTS of one owner, where the order lists
##    `starvation` before `priority` (listed after it, the bound only orders
##    requests of equal priority):
##
##    1. the held request keeps its place until it is granted or leaves;
##    2. after `UrgentStartsInARow` grants to `urgent` requests past an older
##       one, requests are tried oldest first until one is granted;
##    3. an `urgent` request goes first;
##    4. each other level of priority counts as `StarvedPriorityLeadMillis`
##       of extra waiting, and the longest wait goes first.
##
## A request that does not fit is skipped and the next one tried (backfill);
## behind a request held under `starvation`, only within the hold's limits.
##
## WHY THE DEFAULT IS FIRST COME FIRST SERVED AND NOT AN EQUAL SPLIT. Dividing
## the host equally between busy groups slows every concurrent build; serving
## the group that arrived first until it is done shortens the average wait,
## and the waits that matter -- a session whose prompt cache is about to
## expire -- are served by the priority and deadline keys above it. A host
## that wants equal shares says so with `fair-share`.
##
## This module is pure: it holds no daemon state and does no I/O, so the order
## can be tested without a daemon. The daemon builds the inputs from its lease
## table, asks `next` for a request, checks whether it fits, and reports each
## grant back with `noteGranted` so the owners' shares and the groups'
## fair-share figures stay current for the rest of the pass.

import std/[algorithm, math, sets, strutils, tables]

import runquota_core
import runquota_admission/types

export types

const libraryName* = "runquota_admission"

const DefaultMaxWaitMillis* = 120_000'i64
  ## The default starvation bound: two minutes, below the shortest provider
  ## prompt-cache lifetime (five minutes), so a session held back by others
  ## still runs before its cache goes cold.

const StarvedPriorityLeadMillis* = 30 * 60_000'i64
  ## What one level of group priority is worth among STARVED requests of one
  ## owner: a request goes before one that has waited up to this much longer.
  ## It is also the bound between the levels below `urgent`: a starved
  ## request is never passed by one of those that arrived more than (levels
  ## between them) x this after it. Both requests age alike, so their order
  ## stays the same while they wait.

const UrgentStartsInARow* = 3'u32
  ## How many starved `urgent` requests of one owner may be granted past an
  ## older request before the oldest has its turn: every fourth grant is the
  ## oldest's that can be granted. `urgent` has no bound in time, so this
  ## count is what keeps a stream of urgent work from holding everything else
  ## back for ever.

const DefaultAdmissionOrder* = [akStarvation, akPriority, akCacheDeadline,
    akArrival]
  ## The order when the host configures none.

const FairShareHalfLifeMillis* = 60_000'i64
  ## How fast a group's fair-share figure forgets: each moment's CPU counts
  ## half as much a minute later. Short enough that a session is not held
  ## back for a build it finished minutes ago, long enough that a group
  ## whose leases just ended does not win the next slot straight back.

proc libraryInfo*(): LibraryInfo =
  LibraryInfo(name: libraryName)

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

proc parseAdmissionKey*(text: string; key: var AdmissionKey): bool =
  ## The key `text` spells, exactly (no case folding: the file's spelling is
  ## the one the status output prints back).
  for candidate in AdmissionKey:
    if $candidate == text:
      key = candidate
      return true
  false

proc parseAdmissionOrder*(names: openArray[string]; order: var seq[AdmissionKey];
                          error: var string): bool =
  ## Validate a configured order. Refused, with `error` saying why: an empty
  ## list (plain arrival order is written `[arrival]`), a key that is not one
  ## of `AdmissionKey`, and a key listed twice (it could only be a mistake
  ## about where it was meant to go).
  order = @[]
  if names.len == 0:
    error = "admission.order is empty; list at least one key (arrival " &
      "order alone is [\"arrival\"])"
    return false
  for name in names:
    var key: AdmissionKey
    if not parseAdmissionKey(name, key):
      var known: seq[string] = @[]
      for candidate in AdmissionKey:
        known.add($candidate)
      error = "unknown admission.order key `" & name & "`; expected " &
        known.join(", ")
      return false
    if key in order:
      error = "admission.order lists `" & name & "` twice"
      return false
    order.add(key)
  true

proc parseShareBetweenUsers*(text: string; share: var ShareBetweenUsers): bool =
  for candidate in ShareBetweenUsers:
    if $candidate == text:
      share = candidate
      return true
  false

proc effectiveOrder*(policy: AdmissionPolicy): seq[AdmissionKey] =
  ## The order in force: the configured one, or the default when none is set.
  if policy.order.len == 0: @DefaultAdmissionOrder else: policy.order

# ---------------------------------------------------------------------------
# The fair-share figure
# ---------------------------------------------------------------------------

proc decayFactor(elapsedMillis: int64): float64 =
  if elapsedMillis <= 0: 1.0
  else: pow(0.5, float64(elapsedMillis) / float64(FairShareHalfLifeMillis))

proc decayedCpu*(figure: float64; heldCpuMilli: uint64;
                 elapsedMillis: int64): float64 =
  ## Bring a group's decayed past CPU forward by `elapsedMillis`, during
  ## which it held `heldCpuMilli` throughout. Milli-CPU x seconds.
  ##
  ## The figure is the integral of held CPU with each moment weighted by
  ## 2^(-age / half-life). Over an interval of length t with constant held
  ## CPU h, the old figure decays by d = 2^(-t/H) and the interval adds
  ## h * (H / ln 2) * (1 - d) -- the closed form of that integral.
  let d = decayFactor(elapsedMillis)
  let horizonSeconds = float64(FairShareHalfLifeMillis) / 1000.0 / ln(2.0)
  figure * d + float64(heldCpuMilli) * horizonSeconds * (1.0 - d)

proc committedCpu*(heldCpuMilli: uint64): float64 =
  ## What leases holding `heldCpuMilli` now will add to the decayed figure if
  ## they keep running: h * H / ln 2 (the integral of h * 2^(-t/H) over all
  ## future t). Counting it is what lets one pass spread the slots it frees
  ## between busy groups.
  float64(heldCpuMilli) * float64(FairShareHalfLifeMillis) / 1000.0 / ln(2.0)

proc fairShareFigure*(decayedPast: float64; heldCpuMilli: uint64): float64 =
  ## The figure `fair-share` orders by: the group's decayed past CPU (brought
  ## up to now with `decayedCpu`) plus `committedCpu` of what it holds now.
  decayedPast + committedCpu(heldCpuMilli)

# ---------------------------------------------------------------------------
# The order
# ---------------------------------------------------------------------------

proc isStarved*(request: PendingRequest; policy: AdmissionPolicy): bool =
  ## Whether `request` has waited at least the starvation bound, under an
  ## order that has one.
  policy.maxWaitMillis > 0 and request.waitedMillis >= policy.maxWaitMillis and
    akStarvation in policy.effectiveOrder

proc arrivalCmp(a, b: PendingRequest): int =
  ## `arrival`, which also ends every order: the group that became busy
  ## first, then within one group the request's class and its own arrival.
  if a.groupArrival != b.groupArrival:
    return cmp(a.groupArrival, b.groupArrival)
  if a.localRank != b.localRank:
    return cmp(a.localRank, b.localRank)
  cmp(a.queueOrder, b.queueOrder)

proc isUrgent(request: PendingRequest): bool =
  request.groupPriority == sessionPriorityUrgent

proc effectiveWaitMillis(request: PendingRequest): int64 =
  ## How long a starved request counts as having waited, with its group
  ## priority's lead (`StarvedPriorityLeadMillis`).
  request.waitedMillis +
    int64(ord(request.groupPriority)) * StarvedPriorityLeadMillis

proc orderCmp*(a, b: PendingRequest; order: openArray[AdmissionKey];
               fairShareOf: proc (r: PendingRequest): float64 {.closure.} = nil):
    int =
  ## Compare two requests of one share under `order`; negative when `a` goes
  ## first. `fairShareOf`, when given, supplies the current fair-share figure
  ## (the plan raises it as it grants); otherwise the request's own
  ## `fairShareCpu` is used. The `starved` flags are set by `planAdmission`.
  for key in order:
    case key
    of akStarvation:
      if a.starved != b.starved:
        return (if a.starved: -1 else: 1)
      if a.starved:
        # Starved requests among themselves. An order that lists `priority`
        # puts `urgent` first and gives each other level a bounded lead; the
        # order between two owners never lists it (`crossOwnerOrder`), so no
        # owner gains by it.
        if akPriority in order:
          # THE HELD REQUEST KEEPS ITS PLACE. Freed capacity has been
          # collected for it; a new head would start the hold again and
          # spend what was collected.
          if a.held != b.held:
            return (if a.held: -1 else: 1)
          # Every fourth grant is the oldest's (`UrgentStartsInARow`). One
          # that cannot be granted leaves the turn to the next oldest.
          if a.oldestsTurn and b.oldestsTurn:
            return cmp(a.queueOrder, b.queueOrder)
          if a.isUrgent != b.isUrgent:
            return (if a.isUrgent: -1 else: 1)
          let c = cmp(b.effectiveWaitMillis, a.effectiveWaitMillis)
          if c != 0:
            return c
        # Otherwise, and between equals: oldest first.
        return cmp(a.queueOrder, b.queueOrder)
    of akPriority:
      if a.groupPriority != b.groupPriority:
        return (if a.groupPriority > b.groupPriority: -1 else: 1)
    of akCacheDeadline:
      if a.cacheDeadlinePresent != b.cacheDeadlinePresent:
        # A group whose cache will expire goes before one with none to lose.
        return (if a.cacheDeadlinePresent: -1 else: 1)
      if a.cacheDeadlinePresent and
          a.cacheDeadlineUnixMillis != b.cacheDeadlineUnixMillis:
        return cmp(a.cacheDeadlineUnixMillis, b.cacheDeadlineUnixMillis)
    of akFairShare:
      if a.groupKey != b.groupKey:
        let fa = if fairShareOf.isNil: a.fairShareCpu else: fairShareOf(a)
        let fb = if fairShareOf.isNil: b.fairShareCpu else: fairShareOf(b)
        if fa != fb:
          return cmp(fa, fb)
    of akArrival:
      let c = arrivalCmp(a, b)
      if c != 0:
        return c
  arrivalCmp(a, b)

proc groupOrderLess*(a, b: PendingRequest): bool =
  ## The DEFAULT order of two requests of one owner.
  orderCmp(a, b, DefaultAdmissionOrder) < 0

proc ownerTieLess*(a, b: PendingRequest): bool =
  ## Between the next requests of two owners whose dominant shares are equal
  ## (for example, both hold nothing yet). GROUP ATTRIBUTES ARE NOT CONSULTED:
  ## an owner sets its own groups' priority and cache deadline, and those rank
  ## only that owner's requests, so a user who marks every group `urgent`
  ## gains nothing over another user. A starved request goes first (only an
  ## order with `starvation` starves one), then the group that became busy
  ## first, then the request that arrived first.
  ##
  ## TWO STARVED REQUESTS COMPARE BY THEIR OWN ARRIVAL ALONE. Priority may
  ## have chosen which starved request an owner offers next, and that one's
  ## group may have been busy for longer than its oldest request's group. By
  ## the group's place, the owner's priority would then move it ahead of
  ## another owner. By arrival it can only ever move it back.
  if a.starved != b.starved:
    return a.starved
  if a.starved:
    return a.queueOrder < b.queueOrder
  if a.groupArrival != b.groupArrival:
    return a.groupArrival < b.groupArrival
  a.queueOrder < b.queueOrder

proc crossOwnerOrder*(order: openArray[AdmissionKey]): seq[AdmissionKey] =
  ## The keys of `order` that may decide between two OWNERS' requests: every
  ## key but `priority` and `cache-deadline`. Those two are group attributes
  ## an owner sets for its own groups, and they rank only that owner's
  ## requests, whatever the division between owners is: otherwise a user who
  ## marks every group `urgent` would go before every other user. What is
  ## left -- `starvation`, `fair-share`, `arrival` -- the daemon measures; no
  ## client sets it.
  for key in order:
    if key notin {akPriority, akCacheDeadline}:
      result.add(key)

type
  AdmissionPlan* = object
    ## One pass over the queue. Build it with `planAdmission`, then call
    ## `next` until it returns false or the caller stops.
    policy: AdmissionPolicy
    order: seq[AdmissionKey]
    crossOrder: seq[AdmissionKey]
      ## `crossOwnerOrder(order)`: how `sbuNone` picks between owners.
    owners: seq[string]
      ## Owners with requests, in first-seen order of `requests`; kept as a
      ## sequence so iteration is deterministic. Each owner's requests are
      ## ordered on their own under both divisions, because the owner-set
      ## keys never compare two owners' requests.
    byOwner: Table[string, seq[PendingRequest]]
    cursor: Table[string, int]
    load: Table[string, OwnerLoad]
    fairShare: Table[string, float64]
      ## Each group's fair-share figure, raised by `noteGranted`.
    urgentRun: Table[string, uint32]
      ## `AdmissionPolicy.urgentRun`, brought up to date by `noteGranted`.
    offered: PendingRequest
      ## The request `next` returned last: what `noteGranted` is about.
    granted: HashSet[uint64]
      ## The ids granted in this plan.

proc sortRemaining(plan: var AdmissionPlan; owner: string) =
  ## Order what `owner` has not been offered yet, by the figures as they
  ## stand now.
  let figures = plan.fairShare
  let order = plan.order
  let figureOf = proc (r: PendingRequest): float64 =
    figures.getOrDefault(r.groupKey, r.fairShareCpu)
  let start = plan.cursor[owner]
  var tail = plan.byOwner[owner][start .. ^1]
  if akPriority in order:
    # THE OLDEST'S TURN: while it is due, every starved request of the owner
    # is tried by its arrival. The first grant ends it (`noteUrgentRun`).
    let due = plan.urgentRun.getOrDefault(owner, 0'u32) >= UrgentStartsInARow
    for request in tail.mitems:
      request.oldestsTurn = due and request.starved
  tail.sort(proc (a, b: PendingRequest): int = orderCmp(a, b, order, figureOf))
  for i, request in tail:
    plan.byOwner[owner][start + i] = request

proc crossOwnerLess(plan: AdmissionPlan; a, b: PendingRequest): bool =
  ## Under `sbuNone`: whether owner A's next request `a` goes before owner
  ## B's next request `b`, by `crossOwnerOrder` and the current figures.
  ## Comparing only the two owners' NEXT requests is what keeps the
  ## owner-set keys inside each owner (a comparison of arbitrary requests of
  ## two owners that skipped those keys would not be transitive).
  let figures = plan.fairShare
  let figureOf = proc (r: PendingRequest): float64 =
    figures.getOrDefault(r.groupKey, r.fairShareCpu)
  orderCmp(a, b, plan.crossOrder, figureOf) < 0

proc planAdmission*(requests: openArray[PendingRequest];
                    load: Table[string, OwnerLoad];
                    policy: AdmissionPolicy): AdmissionPlan =
  ## Order `requests` for one admission pass. `load` is what each owner's
  ## granted leases hold now; an owner absent from it holds nothing.
  result.policy = policy
  result.order = policy.effectiveOrder
  result.crossOrder = crossOwnerOrder(result.order)
  result.load = load
  result.urgentRun = policy.urgentRun
  for request in requests:
    var entry = request
    entry.starved = entry.isStarved(policy)
    entry.held = policy.heldId != 0'u64 and entry.id == policy.heldId
    if not result.fairShare.hasKey(entry.groupKey):
      result.fairShare[entry.groupKey] = entry.fairShareCpu
    if not result.byOwner.hasKey(entry.owner):
      result.byOwner[entry.owner] = @[]
      result.cursor[entry.owner] = 0
      result.owners.add(entry.owner)
    result.byOwner[entry.owner].add(entry)
  for owner in result.owners:
    result.sortRemaining(owner)

proc dominantShare(plan: AdmissionPlan; owner: string): float64 =
  ## The larger of the owner's CPU and memory shares of the host. A zero
  ## capacity contributes nothing rather than dividing by zero.
  let held = plan.load.getOrDefault(owner, OwnerLoad())
  var cpuShare = 0.0
  var memoryShare = 0.0
  if plan.policy.capacityCpuMilli > 0'u64:
    cpuShare = float64(held.cpuMilli) / float64(plan.policy.capacityCpuMilli)
  if plan.policy.capacityMemoryBytes > 0'u64:
    memoryShare = float64(held.memoryBytes) /
      float64(plan.policy.capacityMemoryBytes)
  max(cpuShare, memoryShare)

proc next*(plan: var AdmissionPlan; request: var PendingRequest): bool =
  ## The next request to try, or false when every request has been offered.
  ## Each request is returned at most once per plan.
  var chosen = ""
  var found = false
  var chosenShare = 0.0
  for owner in plan.owners:
    let position = plan.cursor[owner]
    if position >= plan.byOwner[owner].len:
      continue
    let head = plan.byOwner[owner][position]
    if plan.policy.shareBetweenUsers == sbuNone:
      # No division: the owner whose next request goes first by the keys
      # that may compare two owners.
      if not found or plan.crossOwnerLess(head,
          plan.byOwner[chosen][plan.cursor[chosen]]):
        chosen = owner
        found = true
      continue
    let share = plan.dominantShare(owner)
    if not found or share < chosenShare or
        (share == chosenShare and ownerTieLess(head,
          plan.byOwner[chosen][plan.cursor[chosen]])):
      chosen = owner
      chosenShare = share
      found = true
  if not found:
    return false
  request = plan.byOwner[chosen][plan.cursor[chosen]]
  inc plan.cursor[chosen]
  plan.offered = request
  true

proc urgentRun*(plan: AdmissionPlan): Table[string, uint32] =
  ## The counts to give the next pass (`AdmissionPolicy.urgentRun`). An owner
  ## with nothing in this plan has none: nothing of theirs waited, so
  ## nothing was passed.
  for owner, count in plan.urgentRun.pairs:
    if count > 0'u32 and plan.byOwner.hasKey(owner):
      result[owner] = count

proc policyForSome*(policy: AdmissionPolicy; requests,
                    some: openArray[PendingRequest]): AdmissionPolicy =
  ## `policy` for a plan of only `some` of the waiting `requests`. An owner
  ## whose oldest starved request is not among them keeps no count: the turn
  ## is that request's, not that of the oldest in the plan.
  result = policy
  if policy.urgentRun.len == 0:
    return
  var oldest: Table[string, PendingRequest]
  for request in requests:
    if request.isStarved(policy) and (request.owner notin oldest or
        request.queueOrder < oldest[request.owner].queueOrder):
      oldest[request.owner] = request
  var planned: HashSet[uint64]
  for request in some:
    planned.incl(request.id)
  for owner, request in oldest.pairs:
    if request.id notin planned:
      result.urgentRun.del(owner)

proc noteUrgentRun(plan: var AdmissionPlan; request: PendingRequest): bool =
  ## Count a grant towards the oldest request's turn. True when that changes
  ## whose turn it is.
  if akPriority notin plan.order or not request.starved:
    return false
  let owner = request.owner
  let before = plan.urgentRun.getOrDefault(owner, 0'u32)
  var oldest = true
  for other in plan.byOwner[owner]:
    if other.starved and other.id notin plan.granted and
        other.queueOrder < request.queueOrder:
      oldest = false
      break
  # ONLY AN URGENT GRANT TO A REQUEST THAT IS NOT THE OLDEST LEAVES A TURN
  # OPEN. A small urgent request that is backfilled while the oldest does not
  # fit must not use the turn up, or such grants could use up every one; any
  # other grant is the older work the turn is for, a held request's too.
  let after =
    if oldest or (request.oldestsTurn and not request.isUrgent): 0'u32
    elif request.isUrgent: min(before + 1'u32, UrgentStartsInARow)
    else: before
  plan.urgentRun[owner] = after
  (before >= UrgentStartsInARow) != (after >= UrgentStartsInARow)

proc addLoad*(plan: var AdmissionPlan; owner: string; load: OwnerLoad) =
  ## Counts `load` towards what `owner` holds, from the next `next` on: for a
  ## caller that left it out of `planAdmission`'s `load` at first.
  var held = plan.load.getOrDefault(owner, OwnerLoad())
  held.cpuMilli += load.cpuMilli
  held.memoryBytes += load.memoryBytes
  plan.load[owner] = held

proc noteGranted*(plan: var AdmissionPlan; owner: string;
                  cpuMilli, memoryBytes: uint64; groupKey = "") =
  ## Record that the caller granted the request `next` returned last, of
  ## `owner` in group `groupKey`, so the next `next` sees the owner's larger
  ## share, under `fair-share` the group's larger figure, and whether the
  ## oldest request's turn has come (`UrgentStartsInARow`).
  var held = plan.load.getOrDefault(owner, OwnerLoad())
  held.cpuMilli += cpuMilli
  held.memoryBytes += memoryBytes
  plan.load[owner] = held
  plan.granted.incl(plan.offered.id)
  var resort = plan.noteUrgentRun(plan.offered)
  if akFairShare in plan.order and plan.fairShare.hasKey(groupKey):
    plan.fairShare[groupKey] += committedCpu(cpuMilli)
    # Only this group's figure moved, and only upward; re-order what is left
    # of its owner's requests (`next` compares the owners' next requests by
    # the current figures too). Grants per pass are bounded by the host's
    # capacity, so this is a handful of sorts, not one per request tried.
    resort = true
  if resort and plan.byOwner.hasKey(owner):
    plan.sortRemaining(owner)
