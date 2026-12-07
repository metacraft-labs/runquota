## The learned width of a command: the CPU its runs peaked at, and the
## preferred width a request that left its preferred width to the default is
## given in its place (the `preferred-default` bit of the width block).
##
## WHAT IS LEARNED. Each finish that succeeded and carries a CPU profile, of
## a host lease that is not resizable, records one `WidthObservation` in the
## command's learned row: the profile's largest sample (milli-CPUs over one
## profile interval), the width the lease was granted, the owner whose run
## it was, and whether the daemon judged the run uncontended. The row
## keeps each owner's last `WidthHistory` runs, oldest first. Totals alone
## do not teach a width: the mean CPU of a run (its CPU time over its
## duration) reads a bursty command low, and a command whose width reaches
## it as a flag would then be granted less on every run.
##
## * ONLY A SUCCESS: a run that failed in its first second, was interrupted
##   or was killed peaked at whatever it reached before it ended, which says
##   nothing about the width the command needs.
## * ONLY A LEASE THAT IS NOT RESIZABLE: a resizable lease's width moves
##   while it runs, so neither its grant nor its charge at the end is the
##   room the run had.
## * EACH OWNER'S OWN RUNS: the row is shared by every user of a launcher
##   and command stats id, and a run's profile is the client's own report.
##   A width learned from another owner's runs would let one user narrow or
##   widen another's grants; from one's own, it changes nothing a caller
##   could not already ask for with an explicit width.
##
## THE LEARNED WIDTH of an owner is known from `MinLearnedWidthFinishes` of
## their runs on. It is the `LearnedWidthQuantile` quantile (nearest rank)
## of the recorded peaks, in whole slots. A part of a slot above
## `WidthNoiseMilli` counts as a slot; one at or below it is the noise of the
## tree's own launcher and shell, and a command that keeps two CPUs busy is
## not asked three for it. A high quantile, not a mean: a run that shared a
## busy host peaks lower, and pulls the figure down only when nearly every
## recorded run did.
##
## A NARROW GRANT CANNOT TEACH A NARROW WIDTH BY ITSELF. A command given its
## width as a flag (`-j N`) can never peak above its grant, so a run granted
## fewer slots than the command could use shows only that it used what it
## got. The learned width replaces the default only when a recorded run had
## room above the learned width and LEFT IT UNUSED: it was granted more than
## the learned width, its peak, in slots rounded as the width is, was at
## most the learned width, and the daemon judged it UNCONTENDED
## (`roomShown`). A run that was granted more and used it shows the
## opposite. Otherwise the preferred width is the larger of the default and
## the learned width. Once no recorded run shows unused room, the next
## request goes back to the default and the row is checked against a wider
## grant again.
##
## ONLY AN UNCONTENDED RUN SHOWS ROOM. A run that shared a busy host may have
## peaked below its grant because the CPU was not there, not because the
## command could not use it. The daemon judges contention from its ambient
## CPU samples over the run (`cpu_shape.contention`), and with capture off
## it takes none: every run is then unjudged, none shows room, and the
## preferred width is never narrower than the default. Contended and
## unjudged runs still count toward the quantile, which can only widen the
## request without shown room.
##
## Pure: no clock, no I/O, no daemon state.

import std/algorithm

import runquota_core/cpu_profile
import runquota_persistence/types

const
  WidthHistory* = 16
    ## The runs a learned row remembers per owner.
  MinLearnedWidthFinishes* = 3
    ## The runs a learned width needs, as a learned memory cap does
    ## (`MinLearnedCapFinishes`): one run that did no work does not size the
    ## next.
  LearnedWidthQuantile* = 0.9
  WidthNoiseMilli* = 100'u32

type
  LearnedWidth* = object
    known*: bool
    widthMilli*: uint32
      ## Whole slots, in milli-CPUs, at least one slot.
    peakMilli*: uint32
      ## The quantile peak the width was rounded from.
    roomShown*: bool
      ## A recorded run judged uncontended was granted more than
      ## `widthMilli` and peaked at most at it.
    runs*: int
      ## The owner's recorded runs the width was learned from.

proc profilePeakMilli*(profile: CpuProfile): uint32 =
  ## The largest sample of `profile`, or 0 when no profile was taken.
  if profile.intervalMillis == 0'u32:
    return 0'u32
  for sample in profile.samples:
    result = max(result, uint32(sample))

proc boundHistory*(history: var seq[WidthObservation]) =
  ## Keeps each owner's last `WidthHistory` runs, in order.
  var kept: seq[WidthObservation]
  for i in countdown(history.high, 0):
    var count = 0
    for entry in kept:
      if entry.ownerId == history[i].ownerId:
        inc count
    if count < WidthHistory:
      kept.add(history[i])
  kept.reverse()
  history = kept

proc noteWidth*(history: var seq[WidthObservation];
                peakMilli, grantMilli: uint32; ownerId: int64;
                uncontended: bool): bool =
  ## Records one run of `ownerId`, dropping that owner's oldest past
  ## `WidthHistory`. `uncontended` is true only for a run the daemon judged
  ## uncontended (not for a contended or an unjudged one). False, and
  ## nothing recorded, for a run with no peak (no profile, or a profile of
  ## an idle tree) or no grant.
  if peakMilli == 0'u32 or grantMilli == 0'u32:
    return false
  history.add(WidthObservation(peakMilli: peakMilli, grantMilli: grantMilli,
    ownerId: ownerId, uncontended: uncontended))
  history.boundHistory()
  true

proc slotsOf(peakMilli: uint32): uint32 =
  let whole = peakMilli div 1000'u32
  let part = peakMilli mod 1000'u32
  max(1'u32, whole + (if part > WidthNoiseMilli: 1'u32 else: 0'u32))

proc learnedWidth*(history: openArray[WidthObservation];
                   ownerId: int64): LearnedWidth =
  ## The learned width of `ownerId`'s runs in a row's history (see the
  ## module header).
  var peaks: seq[uint32]
  for entry in history:
    if entry.ownerId == ownerId:
      peaks.add(entry.peakMilli)
  result.runs = peaks.len
  if peaks.len < MinLearnedWidthFinishes:
    return
  peaks.sort()
  let rank = max(1, int(float64(peaks.len) * LearnedWidthQuantile + 0.999999))
  result.known = true
  result.peakMilli = peaks[min(rank, peaks.len) - 1]
  result.widthMilli = slotsOf(result.peakMilli) * 1000'u32
  for entry in history:
    # The run's peak in slots, rounded as the width is: a peak of 2017
    # under a 4-slot grant used two slots and left two -- if the host had
    # the CPU to give it, which only an uncontended run shows.
    if entry.ownerId == ownerId and entry.uncontended and
        entry.grantMilli > result.widthMilli and
        slotsOf(entry.peakMilli) * 1000'u32 <= result.widthMilli:
      result.roomShown = true
      break

proc preferredFor*(learned: LearnedWidth;
                   minMilli, sentPreferredMilli: uint32): uint32 =
  ## The preferred width a `preferred-default` request is given: the
  ## learned width when a recorded run left room above it unused, else the
  ## larger of the default sent and the learned width; never below the
  ## minimum. The width sent when nothing is learned.
  if not learned.known:
    return sentPreferredMilli
  let chosen =
    if learned.roomShown: learned.widthMilli
    else: max(learned.widthMilli, sentPreferredMilli)
  max(chosen, minMilli)
