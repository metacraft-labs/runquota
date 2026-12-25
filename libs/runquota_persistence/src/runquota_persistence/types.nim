const PeakWindowSize* = 8
  ## How many recent run peaks, and how many recent finishes, a learned row
  ## keeps (`LearnedEstimateRow.peakWindow`, `recentFinishes`).

from runquota_core/memory_cap import RunEnding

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

  MemoryFinishKind* = enum
    ## How a finish ended, as far as the memory a command needs goes.
    mfRanToEnd
      ## It ran to its own end: succeeded, failed by exit status, crashed,
      ## or ran on past a memory-cap warning. Its peak is a peak of the
      ## command, and enters the peak window.
    mfMemoryKill
      ## Stopped for memory by something other than its own cap: an OOM
      ## kill, or a kill (or an allocation refused) at the kill figure,
      ## which is reported as a breach of a `budget` cap. Two among the
      ## last finishes raise the admission figure.
    mfStopped
      ## Stopped any other way: timed out, cancelled, never launched, or
      ## stopped at a cap of its own (learned, declared or the run's size).
      ## Neither a peak of the command nor a sign the host was short.

  MemoryFinish* = object
    ## One of a command's recent finishes (`LearnedEstimateRow.recentFinishes`).
    kind*: MemoryFinishKind
    peakBytes*: uint64
    leaseMemoryBytes*: uint64
      ## For an `mfMemoryKill`, the tree's peak and the memory its lease
      ## held; 0 for the other kinds, which the kill rule does not read.

  PeakRun* = object
    ## The run one entry of the peak window came from.
    peakBytes*: uint64
      ## The entry's peak again. It is what ties the two together: a window
      ## an older daemon wrote since has peaks no `PeakRun` names.
    unixMillis*: uint64
    ending*: RunEnding
    endingCode*: uint32
      ## The exit status or the signal, as in `PeakOrigin`.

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
    peakWindow*: seq[uint64]
      ## THE PEAK WINDOW: the tree peaks of the command's last
      ## `PeakWindowSize` finishes that ran to their own end
      ## (`mfRanToEnd`), oldest first. The peak of one that failed or
      ## crashed is there only when it was above the corroborated peak: such
      ## a run may raise the figures, never lower them. Its second-largest entry, once it
      ## holds three, is the corroborated peak that the admission figure
      ## and the learned cap are computed from
      ## (`runquota_daemon/memory_caps`). Empty for a row written before it
      ## existed, until that row's next finish.
    peakRuns*: seq[PeakRun]
      ## The runs the peaks of `peakWindow` came from, oldest first, at most
      ## `PeakWindowSize`. Fewer than the window for a row whose peaks were
      ## recorded before this was.
    recentFinishes*: seq[MemoryFinish]
      ## The command's last `PeakWindowSize` successes and memory kills,
      ## oldest first: what the kill rule counts its memory kills among. A
      ## run that failed or was stopped another way is not recorded, so it
      ## never pushes a kill out (rows written before that rule may hold
      ## `mfStopped` entries).

  EstimateStore* = ref object
    mode*: PersistenceMode
    dbPath*: string
    queueCapacity*: int
