type
  LibraryInfo* = object
    name*: string
  PersistenceMode* = enum
    pmInMemory
    pmSqlite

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

  EstimateStore* = ref object
    mode*: PersistenceMode
    dbPath*: string
    queueCapacity*: int
