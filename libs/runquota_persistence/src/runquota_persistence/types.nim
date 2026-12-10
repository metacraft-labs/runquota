type
  LibraryInfo* = object
    name*: string
  PersistenceMode* = enum
    pmInMemory
    pmSqlite

  WidthObservation* = object
    ## What one finish taught about its command's width: the largest sample
    ## of its CPU profile and the width its lease was granted, both in
    ## milli-CPUs, and the owner (peer credentials) whose run it was. A run
    ## granted fewer slots than its command could use peaks at its grant,
    ## so the grant is kept beside the peak: it says whether the run had
    ## room it did not use. The owner keeps one user's runs from setting
    ## another's width: a request is given a width learned from its own
    ## owner's runs only.
    peakMilli*: uint32
    grantMilli*: uint32
    ownerId*: int64
    freeAboveGrant*: bool
      ## The daemon judged from the host's ambient CPU samples over the run
      ## that the CPU free to it (the host's CPUs minus the load that was
      ## not its own) stayed at least its grant plus one slot. False when it
      ## did not, and when it could not be judged (capture off, so no
      ## samples): a run that shared a busy host may have peaked below its
      ## grant for want of CPU, so only a run that had CPU free above its
      ## grant shows that its command left room unused.

  LearnedEstimateRow* = object
    scope*: string
    commandStatsId*: string
    conservativeMemoryBytes*: uint64
    recentPeakMemoryBytes*: uint64
    sampleCount*: uint32
    lastOutcome*: uint32
    updatedUnixMillis*: uint64
    maxObservedPeakBytes*: uint64
      ## The largest tree peak of a SUCCESSFUL finish whose peak was measured
      ## by the memory cap's own mechanism: what the learned cap multiplies.
      ## Never fed by `ru_maxrss` or tree sampling, which are lower bounds of
      ## another mechanism; never raised by a breach or an OOM kill.
    declaredCapBytes*: uint64
    declaredByUid*: uint64
    declaredUnixMillis*: uint64
      ## A growth declaration (`runquota expect-growth --to`): the cap the
      ## command's next grants carry at least, who declared it (peer
      ## credentials) and when. All 0 when none.
    lastBreachCapBytes*: uint64
    lastBreachPeakBytes*: uint64
    lastBreachUnixMillis*: uint64
      ## The last run that passed its cap: the cap, its peak and the time,
      ## so a report can say "exceeded its cap of N at T". All 0 when none.
    maxPeakUnixMillis*: uint64
    maxPeakSession*: string
      ## Where `maxObservedPeakBytes` came from: when the finish that set it
      ## was recorded and the name of the session that ran it, so a cap kill
      ## can name the run its cap was learned from. 0 and "" when not
      ## recorded (a row from before these columns).
    taughtBy*: seq[int64]
      ## The owner ids (peer credentials) whose finishes taught this row,
      ## ascending and distinct. The row's figures are the host's, shared
      ## by every user of the command; its `scope` (a session name) is an
      ## identifying detail of these owners, and goes only to them and to a
      ## host administrator. Bounded by the accounts that run on the host.
      ## Empty for a row written before it existed: such a row is nobody's.
    widthHistory*: seq[WidthObservation]
      ## The width the command's recent runs used, oldest first, at most
      ## `runquota_daemon/learned_width.WidthHistory`: one entry per finish
      ## that carried a CPU profile. What the learned width is computed from
      ## (`learned_width`). Empty for a command whose launchers send no
      ## profiles, and for a row written before it existed.

  EstimateStore* = ref object
    mode*: PersistenceMode
    dbPath*: string
    queueCapacity*: int
