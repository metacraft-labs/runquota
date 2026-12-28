import std/strutils

import runquota_protocol/types as protocolTypes
import runquota_protocol/client_namespaces
import runquota_protocol/virtual_machines
import runquota_codec
import runquota_ladder
import runquota_core
import runquota_core/identity_ids
import runquota_core/utf8_text

export protocolTypes
export identity_ids
export client_namespaces
export virtual_machines
export runquota_ladder

const libraryName* = "runquota_protocol"
const RqspMagic* = "RQSP"
const RqspProtocolMajor* = 2'u16
const ClassSocketsServed* = defined(linux)
  ## Whether this build's daemon serves ONE SOCKET PER RESERVATION CLASS
  ## (`ClassSocketsMinor`). Linux first: the claim rests on the kernel
  ## refusing `connect(2)` without write permission on the socket, which
  ## each platform has to be shown to do before its daemon relies on it.
  ## Until then a daemon elsewhere announces `ClassesMinor` and keeps that
  ## minor's behaviour (the class block accepted on its one socket).
const RqspProtocolMinor* = (when ClassSocketsServed: 42'u16 else: 42'u16)
  ## MINOR 42 (`TimeLimitMinor`) ON BOTH ARMS: a request may state the time
  ## after which its client ends the command.
  ##
  ## MINOR 41 (`MemoryFiguresMinor`) ON BOTH ARMS: a finish may carry the
  ## memory its tree could not give back and the memory and swap peaks of the
  ## tree's own cgroup. The launchers here send them with `memory-need` on; a
  ## daemon records what a client sends.
  ##
  ## MINOR 40 (`LeaseWitnessMinor`) ON BOTH ARMS: `LeaseRunning` may name the
  ## cgroup of the lease's tree. Only a Linux client has one to name; a
  ## daemon elsewhere reads the field and uses none.
  ##
  ## MINOR 39 (`PeakOriginMinor`) ON BOTH ARMS: a grant that carries the
  ## command's corroborated peak also says which run it came from, on every
  ## platform.
  ##
  ## MINOR 38 (`SizedSubLeaseMinor`) ON BOTH ARMS: a build engine's
  ## sub-lease may hold memory inside its parent, on every platform.
  ##
  ## MINOR 37 (`PartialTreeMinor`) ON BOTH ARMS: a finish may say that its
  ## figures cover only part of the tree, on every platform.
  ##
  ## MINOR 35 (`RunExtensionMinor`) ON BOTH ARMS: an extension may be keyed
  ## on the run rather than on an execution, on every platform.
  ##
  ## MINOR 34 (`RunAttributionMinor`) ON BOTH ARMS: a session may state the
  ## workspace, commit and branch its run was built from, on every platform.
  ##
  ## MINOR 33 (`RecordBenchmarkMinor`) ON BOTH ARMS: a CI job may record a
  ## benchmark through the daemon, which stamps its host and hardware, on
  ## every platform.
  ##
  ## MINOR 32 (`LadderReleaseMinor`) ON BOTH ARMS: an extension's ladder may
  ## release a column an earlier version declared, on every platform.
  ##
  ## MINOR 31 (`FleetConsentMinor`) ON BOTH ARMS: any owner may open or
  ## close their own consent to ship to the fleet store, on every platform.
  ##
  ## MINOR 30 (`CorroboratedPeakMinor`) ON BOTH ARMS: a grant carries the
  ## command's corroborated peak, which a launcher compares with a declared
  ## expected peak, on every platform.
  ##
  ## MINOR 29 (`FleetBackfillMinor`) ON BOTH ARMS: a host administrator may
  ## have the daemon journal its host's rows since a date, on every
  ## platform.
  ##
  ## MINOR 28 (`WarnFirstMinor`) ON BOTH ARMS: a learned or declared cap
  ## is a warning, and the grant carries the kill figure a launcher
  ## enforces instead, on every platform.
  ##
  ## MINOR 27 (`FreeMemoryClampMinor`) ON BOTH ARMS: every platform's
  ## daemon clamps a sub-lease's memory marked clampable to its parent's
  ## free memory.
  ##
  ## MINOR 26 (`FleetExportMinor`) ON BOTH ARMS: a host administrator may
  ## export the ship journal's rows as fleet artifacts and acknowledge
  ## them, on every platform.
  ##
  ## MINOR 25 (`ExtensionSchemaMinor`) ON BOTH ARMS: every platform's
  ## daemon composes an extension's DDL from a declaration's data and runs
  ## no SQL text a client sent.
  ##
  ## MINOR 24 (`StateDependentPeakMinor`) ON BOTH ARMS: a request may say its
  ## command's peak depends on state outside the command, on every platform.
  ##
  ## MINOR 23 (`IdentityMinor`) ON BOTH ARMS: a client may declare its
  ## repositories and tasks and name a task in a finish, on every platform.
  ##
  ## MINOR 22 (`LearnedWidthMinor`) ON BOTH ARMS: a request may leave its
  ## preferred width to the daemon's learned width, on every platform.
  ##
  ## MINOR 21 (`ClientNarrowMinor`) ON BOTH ARMS: a client may narrow its own
  ## resizable lease and declare its plan on every platform.
  ##
  ## MINOR 20 (`ExpectedMemoryMinor`) ON BOTH ARMS: a request may state an
  ## expected peak, which sizes its admission, on every platform.
  ##
  ## MINOR 19 (`MemoryPerSlotMinor`) ON BOTH ARMS: a ranged request may
  ## state its memory per slot, on every platform.
  ##
  ## MINOR 18 (`DaemonRunMinor`) ON BOTH ARMS: every daemon names its run,
  ## and a lease reference from another run is refused on every platform.
  ##
  ## MINOR 17 (`CapProvenanceMinor`) ON BOTH ARMS: a learned cap names the
  ## run its peak came from on every platform.
  ##
  ## MINOR 16 (`DeclinedRetirementMinor`) ON BOTH ARMS: a busy daemon
  ## declines a handover on every platform.
  ##
  ## MINOR 15 (`IoMinor`) ON BOTH ARMS, for the reason minor 14 was: the
  ## I/O figures are every platform's.
  ##
  ## MINOR 14 (`MemoryCapMinor`) ON BOTH ARMS. The memory cap is a feature of
  ## every platform's daemon (the daemon computes the figure; each OS's
  ## launcher enforces it with its own mechanism), so a daemon that does not
  ## serve class sockets announces it too. Its minor then also passes
  ## `ClassSocketsMinor`, which no client gates on: a client finds a class's
  ## socket by its existence beside the endpoint, never by the minor, and
  ## such a daemon creates none (`ClassSocketsServed`). The two arms stay
  ## spelled out so the next minor that is not served everywhere has its
  ## place to diverge again.
  ## MAJOR 2 BECAUSE ``LeaseFinished`` CHANGED SHAPE AND MEANING. The
  ## finish now travels as a CONCLUSION plus the evidence that conclusion
  ## requires, and the ``hardLimitOrOom`` boolean that used to trail it is
  ## gone from the wire entirely. A version-1 peer's payload is one byte
  ## longer and its fields mean different things; no reading of it is
  ## compatible, so nothing here claims one.
  ##
  ## THE BUMP ALSO STOPS THE VERSION OVERSTATING WHAT THE DECODER DOES.
  ## The 3 -> 4 minor bump claimed that an older peer keeps working, and
  ## the decoder never provided it: ``decodeLeaseFinished`` bounds the
  ## wire's outcome ordinal by the RECEIVER's ``high()``, so an older
  ## daemon meeting a newer member REFUSES the frame rather than reading
  ## it compatibly -- and a refused ``LeaseFinished`` is not a lost message
  ## but a lease left holding capacity. Minor versions are negotiated by
  ## nothing: ``compatible`` compares MAJORS only and reports the minor for
  ## information. So a minor bump here would have been a third statement
  ## of a compatibility no code implements. Two peers either agree on the
  ## major or do not speak.
  ##
  ## THE MINOR RESETS TO 0 with the major, as it must: minor 4 of major 2
  ## would name a version that never existed.
  ##
  ## MINOR 1 ANNOUNCES ONE ADDITIVE REQUEST, `DeclarePools` (2026-10-01), and
  ## that is a use of the minor a client really does act on. Nothing about an
  ## existing message changed. But a daemon below ``UnsupportedMessageMinor``
  ## that does not know a message kind does not answer "unsupported": it
  ## fails to decode the frame header and closes the connection, taking every
  ## session on it along. A client that
  ## wants to declare pools therefore reads the daemon's minor from `HelloOk`
  ## (`capabilities.protocolMinor`) first, and sends `DeclarePools` only at
  ## `PoolDeclarationsMinor` or above. The majors still decide whether two
  ## peers speak at all; the minor only says which optional requests the
  ## daemon will understand.
const PoolDeclarationsMinor* = 1'u16
  ## The first daemon minor that understands `DeclarePools`.
const RetirementMinor* = 2'u16
  ## The first daemon minor that understands `RetireDaemon`. MINOR 2 ANNOUNCES
  ## IT, additively and for the same reason minor 1 announced `DeclarePools`:
  ## an older daemon closes the connection on a message kind it does not know,
  ## so a client reads the minor from `HelloOk` before it asks. A daemon below
  ## this minor cannot be asked to make way for a daemon from another build
  ## at all.
const SessionGroupsMinor* = 3'u16
  ## The first daemon minor that understands session groups: the optional
  ## trailing group block of `RegisterSession` and the `UpdateSessionGroup`
  ## request. MINOR 3 ANNOUNCES BOTH, additively. An older daemon refuses a
  ## `RegisterSession` that carries trailing bytes and closes the connection
  ## on an unknown message kind, so a client sends neither below this minor
  ## -- and its session then lands in the interactive group, which is
  ## exactly where the older daemon's admission would have treated it.
const FinishTotalsMinor* = 4'u16
  ## The first daemon minor that reads the optional trailing totals block
  ## of `LeaseFinished` (CPU time, largest resident set, page faults and
  ## duration from the launcher's wait, and an optional CPU profile). MINOR
  ## 4 ANNOUNCES IT, additively: an older daemon refuses a `LeaseFinished`
  ## with trailing bytes as malformed, so a client sends the block only to a
  ## daemon at this minor or above, and an older client's finish, which has
  ## no block, still decodes here with the totals not known.
const NegotiatedWidthsMinor* = 6'u16
  ## The first daemon minor that understands NEGOTIATED WIDTHS: the optional
  ## trailing width block of `RequestLease` and `OfferCandidates` (a CPU
  ## range and the `resizable` flag), and the `LeaseGrowRequest`,
  ## `LeaseResize` and `LeaseResized` messages. MINOR 6 ANNOUNCES THEM,
  ## additively. An older daemon refuses a request with trailing bytes and
  ## closes the connection on a message kind it does not know, so a client
  ## sends neither below this minor and asks for one CPU value instead, as
  ## every client did before ranges existed.
const PressureMinor* = 7'u16
  ## The first daemon minor that understands BUILD-WAIT PRESSURE: the
  ## one-way `PressureReport`, `QueryPressure` and its answer, and bit 2 of
  ## the `LeaseFinished` totals block, which asks for the expected
  ## uncontended duration in the acknowledgement. MINOR 7 ANNOUNCES THEM,
  ## additively: an older daemon closes the connection on a message kind it
  ## does not know and refuses an unknown presence bit, so a client sends
  ## none of them below this minor and reports no pressure there.
const ReclaimedGrantsMinor* = 8'u16
  ## The first daemon minor that may make RECLAIMED grants: admission of a
  ## request's minimum width into CPU it predicts the running leases' tails
  ## leave free. MINOR 8 ANNOUNCES IT. A client asks to be eligible with
  ## bit 1 of the width block's flags (``WidthRange.acceptsReclaimed``),
  ## which every daemon from ``NegotiatedWidthsMinor`` on ignores when it
  ## does not know it, so the bit needs no minor check. The grant is marked
  ## in an optional trailing block of ``LeaseDecisionBatch`` and an
  ## optional trailing flags word of ``LeaseGranted``, which the daemon
  ## writes only when a decision in them IS reclaimed -- and it reclaims
  ## only for a request that set the bit, so an older client never meets
  ## either.
const SizingMinor* = 9'u16
  ## The first daemon minor that understands SIZING: the trailing sizing
  ## block of `RegisterSession` (project and entry point), bits 3-5 of the
  ## `LeaseFinished` totals block (memory profile, IO bytes, `after` lease
  ## ids), and `QuerySizing` / `SizingAnswer`. MINOR 9 ANNOUNCES THEM,
  ## additively: an older daemon refuses trailing bytes, unknown presence
  ## bits and unknown message kinds, so a client sends none of them below
  ## this minor and the declarations and figures are dropped there, never
  ## the session or the finish.
const UnsupportedMessageMinor* = 10'u16
  ## The first daemon minor that ANSWERS A MESSAGE KIND IT DOES NOT KNOW
  ## with `UnsupportedMessage` (`diagUnsupportedMessage`), correlated by the
  ## frame's `request_id`, and keeps the connection and every session on it.
  ## Every daemon below this minor fails to decode the frame header and
  ## closes the connection instead -- the defect the comments on the minors
  ## above route around. MINOR 10 ANNOUNCES THE REPAIR: no message
  ## changed, and the only addition to the wire is the diagnostic code
  ## `diagUnsupportedMessage` (u32 8), which only a client that sent an
  ## unknown kind is ever sent.
  ##
  ## WHY A MINOR FOR SOMETHING NO CLIENT GATES ON. Every other minor here
  ## announces a request a client acts on; this one gates nothing, and must
  ## not -- daemons that close are deployed, so `UnsupportedMessage` is never
  ## a way to discover a feature, and a client still sends a newer kind only
  ## at the minor that announces it. The bump exists so that "which daemons
  ## conform" has an answer an operator can read from `HelloOk` and the spec
  ## can name, rather than a build date. It claims no compatibility the
  ## decoder does not provide, which is what the comment above forbids.
const VirtualMachinesMinor* = 11'u16
  ## The first daemon minor that understands VIRTUAL MACHINES:
  ## `RegisterVirtualMachine`, `VirtualMachineStarted`, and the host link
  ## (`MachineLink`, `MachineReport`) a guest daemon speaks over vsock.
  ## MINOR 11 ANNOUNCES THEM, additively: no existing message changed, and a
  ## client sends none of them below this minor.
const ClassesMinor* = 12'u16
  ## The first daemon minor that understands CLASSES: the trailing class
  ## block of `RegisterSession` (the session group's class, from
  ## `RUNQUOTA_CLASS`), class reservations and the oversubscription target
  ## in admission, and per-class figures in `QueryPressure`. MINOR 12
  ## ANNOUNCES THEM, additively: an older daemon refuses trailing bytes, so
  ## a client sends the class block only at this minor or above, and below
  ## it the session is served without a class -- outside every reservation,
  ## as that daemon serves every session.
const ClassSocketsMinor* = 13'u16
  ## The first daemon minor that serves ONE SOCKET PER RESERVATION CLASS:
  ## `class-<class>.sock` beside the endpoint (`runquota_ipc.classEndpoint`),
  ## whose permissions decide who may claim the class. A connection on a
  ## class socket carries the class, and `HelloOk` there names it
  ## (`HelloOkMessage.connectionClass`, an optional trailing string written
  ## only on a class socket, so the shared socket's `HelloOk` is the bytes
  ## minor 12 sent). On the shared socket a `RegisterSession` with a class
  ## block is refused, naming the class socket. No existing message
  ## changed. A client below this minor sends the class block as at minor
  ## 12 (it knows no class socket); a client at it finds the class's socket
  ## by `RUNQUOTA_CLASS` and does not fall back to the shared one.
const MemoryCapMinor* = 14'u16
  ## The first daemon minor that computes a PER-TASK MEMORY CAP: the
  ## optional cap block of `LeaseGranted` and of each granted decision of a
  ## `LeaseDecisionBatch`, the `lfCapExceeded` finish with the memory-cap
  ## block of `LeaseFinished` (presence bit 6 of its totals block), and
  ## `ExpectGrowth` / `GrowthExpectation`. MINOR 14 ANNOUNCES THEM,
  ## additively, in both directions:
  ##
  ## * CLIENT TO DAEMON, gated as every earlier minor: an older daemon
  ##   refuses an unknown finish ordinal, an unknown presence bit and an
  ##   unknown message kind, so a client sends none of them below this minor
  ##   (a cap kill is reported to such a daemon as the OOM kill it is, and
  ##   the block is dropped).
  ## * DAEMON TO CLIENT, which no earlier minor needed: an older CLIENT
  ##   decodes `LeaseGranted` and the decision batch strictly (no bytes
  ##   after the flags), so a grant carrying the block would be refused by
  ##   it -- and a refused grant is a lease held with nobody to run it. The
  ##   `Hello` carries no minor, so the client ANNOUNCES its own minor with
  ##   a token in `Hello.desiredCapabilities` (`ClientMinorToken`), which
  ##   every daemon ignores token by token, and the daemon writes the block
  ##   only on a connection whose client announced this minor or above. An
  ##   older client announces nothing and is sent exactly the bytes minor 13
  ##   sent it.
const IoMinor* = 15'u16
  ## The first daemon minor that reads the tree's I/O SERIES and BLOCK-I/O
  ## WAIT in a finish (presence bit 7 of its totals block, after the
  ## memory-cap block) and folds them into the learned I/O class, so I/O
  ## pressure becomes an admission input. Client to daemon, gated as every
  ## earlier minor: an older daemon refuses an unknown presence bit, so a
  ## client sends the section only to a daemon at this minor or above, and
  ## drops it otherwise. The I/O TOTALS are not behind it: they travel in
  ## the sizing block's I/O section (`SizingMinor`).
const CapProvenanceMinor* = 17'u16
  ## The first daemon minor that says WHERE A LEARNED CAP CAME FROM: a cap
  ## block flagged `DecisionCapProvenanceBit` is followed by the time the
  ## command's largest successful peak was recorded (u64, Unix ms) and the
  ## name of the session that ran it (string). Daemon to client, gated as
  ## `MemoryCapMinor` is: the daemon sets the bit only on a connection whose
  ## client announced this minor (`ClientMinorToken`); an older client is
  ## sent exactly the minor-14 cap block, and a client at this minor reading
  ## a block without the bit (an older daemon) has no provenance.
const DeclinedRetirementMinor* = 16'u16
  ## The first daemon minor that DECLINES A HANDOVER TO A BUSY DAEMON: a
  ## `RetireDaemon` naming an image digest other than its own, while another
  ## client connection is open, is answered `retirementDeclined` and the
  ## daemon is not marked retiring.
  ## Both directions are gated. The daemon sends `retirementDeclined` only on
  ## a connection whose client announced this minor (`ClientMinorToken`),
  ## because an older client refuses a decision value it does not know; it
  ## answers that client `retirementRefused` instead, which such clients
  ## already join. A daemon below this minor answers `retiring` where this
  ## one declines.
const DaemonRunMinor* = 18'u16
  ## The first daemon minor that NAMES ITS RUN: a random 64-bit identifier
  ## the daemon takes at start, reported in `HelloOk`, and carried by every
  ## lease reference that crosses a connection (`RUNQUOTA_PARENT_LEASE` and
  ## the parent of `RequestSubLease`). Lease ids restart with every daemon
  ## run, so a reference that outlived a restart would otherwise name
  ## whatever lease of the next run has the same id (the user book's "Running
  ## leases across a restart"). Both directions are gated, as for
  ## `MemoryCapMinor`:
  ##
  ## * DAEMON TO CLIENT. An older client decodes `HelloOk` strictly, so the
  ##   run identifier is written only on a connection whose client announced
  ##   this minor (`ClientMinorToken`), after the connection's class string,
  ##   which is then always written (empty on the shared socket).
  ## * CLIENT TO DAEMON. An older daemon refuses trailing bytes, so the
  ##   parent's run identifier trails `RequestSubLease` only to a daemon at
  ##   this minor. A daemon at it refuses a sub-lease whose parent names no
  ##   run (an older client) or another run, with `invalid argument`.
  ##
  ## `ClientNarrowMinor`, reserved as 16 "renumbered if another lands
  ## first", takes the next free minor when it lands.
const MemoryPerSlotMinor* = 19'u16
  ## The first daemon minor that reads a request's memory PER SLOT: with bit
  ## 4 of the width block's flags (`WidthRange.memoryPerSlot`) the memory
  ## field is the reservation for each whole slot of CPU, and the daemon
  ## fits the range against memory as it does against CPU (the request is
  ## judged at its minimum width's memory; the grant reserves the memory of
  ## the widest width in the range that memory leaves room for). Client to
  ## daemon only, and gated: a daemon below this minor ignores the bit, as
  ## it ignores every unknown width flag, and would read the per-slot figure
  ## as the whole reservation, so a client sets it only for a daemon at
  ## this minor and otherwise sends the reservation of the preferred width
  ## (`widthForPeer`). `ClientNarrowMinor`, reserved earlier, still takes the
  ## next free minor when it lands.
const ExpectedMemoryMinor* = 20'u16
  ## The first daemon minor that reads an EXPECTED PEAK on a request: bit 1
  ## of the requester flags word (`ExpectedMemoryBit`) says one follows.
  ## The daemon sizes admission at the larger of the reservation and the
  ## expected peak while the request carries no estimate, whether or not
  ## its command stats id has a learned memory figure (operator decision
  ## 2026-12-10), and ignores it when an estimate is attached; it
  ## records both on the lease. Client to daemon only, and gated: a daemon
  ## below this minor refuses the bit, as it refuses every unknown requester
  ## flag, so a client sends it only to a daemon at this minor or above and
  ## otherwise sends the request without it.
const ClientNarrowMinor* = 21'u16
  ## The first minor at which a resizable lease's holder may lower its own
  ## target (`rqLeaseNarrow`) and declare the width it plans to use
  ## (`rqDeclareLeasePlan`). A client sends neither to an older daemon; there
  ## it keeps its target and waits to be narrowed. Reserved as 16 when it was
  ## specified, and numbered when it landed, as the next free minor.

const LearnedWidthMinor* = 22'u16
  ## The first daemon minor that reads bit 5 of the width block's flags
  ## (`WidthRange.preferredDefault`): the request's preferred width is the
  ## client's default, and the daemon replaces it with the command's learned
  ## width when it has one (`runquota_daemon/learned_width`). An older
  ## daemon ignores the bit, as it ignores every unknown width flag, and
  ## grants within the range as sent; the bit needs no gate, and the minor
  ## only tells a client that it is read. Numbered when it landed, as the
  ## next free minor.

const MaxLeasePlanPhases* = 32
  ## The most phases one `DeclareLeasePlan` may carry: a plan is a handful of
  ## phases (a parallel bulk, a tail), and the bound keeps a declaration's
  ## size and the prediction's walk over it small whatever a client sends.

const IdentityMinor* = 23'u16
  ## The first daemon minor that understands identity declarations: the
  ## one-way `DeclareIdentity` (kind 60) and a finish naming its task (bit
  ## 8 of the `LeaseFinished` totals block). A client sends neither to an
  ## older daemon, which answers an unknown kind with `UnsupportedMessage`
  ## (a reply to a one-way message nobody waits for) and refuses an unknown
  ## presence bit; there its executions carry no task, as before.
  ## Numbered when it landed, as the next free minor.
const StateDependentPeakMinor* = 24'u16
  ## The first daemon minor that reads bit 2 of the requester flags word
  ## (`StateDependentPeakBit`): the request's command has a peak that depends
  ## on state the command does not name, so the daemon grants it no LEARNED
  ## memory cap. Client to daemon only, and gated: a daemon below this minor
  ## refuses the bit, as it refuses every unknown requester flag, so a client
  ## sends it only to a daemon at this minor or above and otherwise sends the
  ## request without it (that daemon then grants the cap it always did).
  ## Numbered when it landed, as the next free minor.
const MaxDeclaredIdentitiesPerConnection*: int = 4096
  ## The most identities one connection may declare. The daemon keeps each
  ## declaration's content for the connection's lifetime, so the number is
  ## bounded per connection and further declarations are refused (counted).
const RequesterRecordBit* = 1'u32
  ## Bit 0 of a request's requester flags word (`DaemonRunMinor`): from the
  ## grant on, the daemon's lease file names the REQUESTING CLIENT ITSELF as
  ## the lease's running child, for the next daemon only. In the daemon that
  ## grants it the lease stays granted and is released with its connection;
  ## `LeaseRunning` later moves the record to the real child. For a client
  ## whose work starts before it can report a child (`runquota
  ## nix-build-hook`'s holder: the worker builds once the claim is
  ## confirmed). Other bits are reserved and refused.
const ExpectedMemoryBit* = 2'u32
  ## Bit 1 of a request's requester flags word (`ExpectedMemoryMinor`): an
  ## expected peak was sent. In `RequestLease` its bytes follow the flags
  ## word as one u64; in `OfferCandidates` they travel in a parallel block
  ## after the requester flags block (a u32 count equal to the number of
  ## candidates, then one u64 per candidate, 0 for a candidate without the
  ## bit), written only when some candidate sets it.
const StateDependentPeakBit* = 4'u32
  ## Bit 2 of a request's requester flags word (`StateDependentPeakMinor`):
  ## the command's peak depends on state outside the command -- an
  ## incremental tool's persistent output (cargo's target directory) decides
  ## whether a run compiles everything or nothing -- so its history says
  ## nothing about the next run's size. The daemon grants such a lease the
  ## cap of a command with no recorded maximum (basis `budget`, or
  ## `declared` when a declaration is the larger), whatever its learned row
  ## holds; its successful finishes still raise that row's maximum. A bit
  ## alone: no bytes follow it, in `RequestLease` or `OfferCandidates`.
const MemoryIsDefaultBit* = 8'u32
  ## Bit 3 of a request's requester flags word (`SizedSubLeaseMinor`): the
  ## request's memory is the client's built-in default, a figure nobody
  ## chose (a plain `runquota run`'s 128 MiB). It is still reserved on the
  ## host as before; the bit only keeps sized sub-leases of the lease from
  ## being held to it (`SubLeaseSizedBit`). No bytes follow it.
const TimeLimitBit* = 16'u32
  ## Bit 4 of a request's requester flags word (`TimeLimitMinor`): the client
  ## ends the command when it has run for a stated time, given as a u64 in
  ## milliseconds (never 0) after the expected peak's, in `RequestLease`; in
  ## `OfferCandidates` as one more parallel list. Only a client that enforces
  ## the end may state it: the daemon takes the command for a short one on
  ## its strength (`admission.small-jobs-pass`).
const KnownRequesterFlags =
  RequesterRecordBit or ExpectedMemoryBit or StateDependentPeakBit or
    MemoryIsDefaultBit or TimeLimitBit
  ## Every requester flag this build reads. Any other bit is refused, so a
  ## newer client's flag is never silently dropped by an older decoder.
const FleetExportMinor* = 26'u16
  ## The first minor that answers `ExportSince` and `AckExport`
  ## (docs/database.md, "Shipping to the fleet store"). A client sends
  ## neither to an older daemon. Numbered when it landed, as the next free
  ## minor.
const MaxExportArtifacts* = 2
  ## One artifact per consent class.
const MaxExportPrunedTables* = 256
  ## The pruned counts an answer may carry: one per journaled table.

const ExtensionSchemaMinor* = 25'u16
  ## The first minor whose `DeclareExtension` carries the extension's ladder
  ## as DATA (operations a daemon composes into DDL itself) instead of SQL
  ## text. Both directions are gated on the client's announced minor
  ## (`ClientMinorToken`): a daemon at this minor reads the data form from a
  ## client that announced this minor or above, and answers any other
  ## client's declaration `refused-format` without running a statement of
  ## it. A client sends the data form to a daemon at this minor or above,
  ## and to an older daemon the DDL its own copy of the composer renders
  ## from the same steps (`runquota_ladder.composeSteps`), so what an older
  ## daemon runs is still RunQuota's composition.
const FreeMemoryClampMinor* = 27'u16
  ## The first daemon minor that reads the `RequestSubLease` FLAGS WORD (a
  ## u32 after the parent's run identifier) and bit 0 of it,
  ## `SubLeaseMemoryClampBit`: the request's memory may be clamped to the
  ## parent's FREE memory -- its memory not held by its other sub-leases --
  ## 0 included. The daemon then grants `min(memory, free)` and never
  ## queues or denies the request for memory; it waits only for CPU. Client
  ## to daemon only, and gated: a daemon below this minor refuses trailing
  ## bytes, so a client writes the word only to a daemon at this minor or
  ## above, and only with a bit set; against an older one it clamps to the
  ## parent's total memory itself (`RUNQUOTA_PARENT_MEMORY_BYTES`).
  ##
  ## WHY. Memory caps are advisory, and a plain `runquota run` declares
  ## 128 MiB that nobody chose. Clamped to the parent's whole memory, each
  ## child held all of it, so siblings under one parent ran one at a time;
  ## only the daemon knows what the other sub-leases hold. Numbered as the
  ## next free minor; renumbered at the landing rebase if another lands
  ## first.
const SubLeaseMemoryClampBit* = 1'u32
  ## Bit 0 of the `RequestSubLease` flags word (`FreeMemoryClampMinor`):
  ## the request's memory is clampable to the parent's free memory.
const SubLeaseSizedBit* = 2'u32
  ## Bit 1 of the `RequestSubLease` flags word (`SizedSubLeaseMinor`): the
  ## sub-lease is SIZED. `memory_bytes` is what the action declares; the
  ## daemon takes the larger of it and the command's learned figure, limits
  ## that to the parent's whole memory, and grants once the parent has that
  ## much free. Under a parent whose memory is only a default it holds 0
  ## bytes. The opposite of clampable: both bits together are refused.
const KnownSubLeaseFlags = SubLeaseMemoryClampBit or SubLeaseSizedBit
  ## Every `RequestSubLease` flag this build reads; any other is refused.
const FleetBackfillMinor* = 29'u16
  ## The first minor that answers `BackfillJournal` (docs/database.md,
  ## "Shipping to the fleet store"). A client sends it to no older daemon.
  ## Numbered when it landed, as the next free minor.
const WarnFirstMinor* = 28'u16
  ## The first daemon minor that WARNS AT A LEARNED CAP AND KILLS ONLY AT THE
  ## BUDGET: a cap block flagged `DecisionCapKillBit` is followed (after the
  ## provenance, when that is flagged too) by the kill figure K as a u64, and
  ## the block's cap is then a warning threshold. Daemon to client, gated as
  ## `CapProvenanceMinor` is: the daemon sets the bit only on a connection
  ## whose client announced this minor. An older client, which would kill at
  ## the cap it is sent, is sent K as a `budget` cap instead
  ## (`memory_caps.capForClientMinor`). A client at this minor reading a
  ## `learned` or `declared` block without the bit (an older daemon) kills
  ## only past the machine's budget. Numbered when it landed, as the next
  ## free minor.
const RecordBenchmarkMinor* = 33'u16
  ## The first minor that answers `RecordBenchmark` (docs/database.md,
  ## "Benchmark records"). A client sends it to no older daemon. Numbered
  ## when it landed, as the next free minor.
const FleetConsentMinor* = 31'u16
  ## The first minor that answers `ShareConsent` (docs/database.md,
  ## "Shipping to the fleet store"). A client sends it to no older daemon.
  ## Numbered when it landed, as the next free minor.
const CorroboratedPeakMinor* = 30'u16
  ## The first daemon minor that SENDS THE COMMAND'S CORROBORATED PEAK P in
  ## a grant: a cap block flagged `DecisionCorroboratedPeakBit` is followed
  ## (after the kill figure, when that is flagged too) by P as a u64. P is
  ## the second-largest peak of the command's recent runs that ran to their
  ## own end, defined once three are recorded; the learned cap and the
  ## admission figure are computed from it. A launcher whose request
  ## declared an expected peak compares the two and says, before the
  ## command starts, when the declaration is far under or far over P.
  ## Daemon to client, gated as `WarnFirstMinor` is: the daemon sets the
  ## bit only on a connection whose client announced this minor, and only
  ## when the command has a P. A client reading no bit has P = 0 and says
  ## nothing. Numbered when it landed, as the next free minor.
const LadderReleaseMinor* = 32'u16
  ## The first minor whose data-form `DeclareExtension` may carry operation
  ## kind 4, RELEASE A COLUMN: a later step's mark that a column an earlier
  ## step declared is releasable from that version on
  ## (`runquota_ladder.releaseColumn`). It composes no DDL; the store
  ## records it with the ladder, and an export policy that keeps releasable
  ## extension text reads it. Both directions are gated on the client's
  ## announced minor, as `ExtensionSchemaMinor` is: a daemon reads kind 4
  ## only from a client that announced this minor or above, and answers
  ## anyone else's `refused-format`, as for any kind its minor does not
  ## define. A client sends a ladder with a release only to a daemon at
  ## this minor or above; against an older daemon it refuses the
  ## declaration itself, `refused-unstorable-version`, sending nothing,
  ## since that daemon could not record the mark (a product may declare
  ## the version before the release there). Numbered when it landed, as the
  ## next free minor.
const RunAttributionMinor* = 34'u16
  ## The first minor whose `RegisterSession` may carry the ATTRIBUTION
  ## BLOCK: the workspace id, commit and branch the session's run was built
  ## from, which the daemon writes into the run's `runs` row in place of
  ## NULL. The block trails the class block; a registration that states an
  ## attribution and names no class writes the class block empty, which a
  ## daemon at this minor reads as "no class" when the attribution follows
  ## it. A client sends the block only to a daemon at this minor or above
  ## (an older daemon refuses trailing bytes); an older client sends none,
  ## and its run's columns stay NULL. Numbered when it landed, as the next
  ## free minor.
const RunExtensionMinor* = 35'u16
  ## The first minor that understands RUN-KEYED EXTENSIONS: operation kind
  ## 5 of a data-form `DeclareExtension` (create a table keyed on the run,
  ## `runquota_ladder.createRunTable`) and the one-way `RunExtensionRow`
  ## (kind 71). Both directions are gated on the announced minor, as
  ## `LadderReleaseMinor` is: a daemon reads kind 5 only from a client
  ## that announced this minor or above, and a client sends a run-keyed
  ## ladder or row only to a daemon at this minor or above; against an
  ## older daemon it answers the declaration itself
  ## `refused-unstorable-version`, sending nothing. Numbered when it
  ## landed, as the next free minor.
const InspectionPartsMinor* = 36'u16
  ## The first minor whose `InspectionRequest` may end with ONE BYTE, 1: the
  ## client joins an answer sent in parts. The daemon then answers with one
  ## or more `InspectionResponse` frames under the request's id, each
  ## carrying the next piece of the text and one byte that says whether
  ## another follows, so an answer is no longer limited by the size of a
  ## frame. A client sends the byte only to a daemon at this minor or above
  ## (an older one refuses trailing bytes); a request without it is answered
  ## in one frame as before, or with an `Error` when the answer does not
  ## fit. Numbered when it landed, as the next free minor.
const PartialTreeMinor* = 37'u16
  ## The first minor whose `LeaseFinished` may say that its figures cover
  ## only PART OF THE TREE (presence bit 9 of the totals block, no fields):
  ## the root died of a signal, so the peak holds only what the root had
  ## waited for (and so do the CPU totals of a tree without a leaf of its
  ## own). The daemon records the execution's `capture_completeness` as
  ## `degraded` and learns that peak only as a lower bound. A client sets the bit only
  ## towards a daemon at this minor or above, since an older one refuses an
  ## unknown presence bit; towards an older daemon the finish is sent
  ## without it. Numbered when it landed, as the next free minor.
const SizedSubLeaseMinor* = 38'u16
  ## The first daemon minor that reads `SubLeaseSizedBit` and
  ## `MemoryIsDefaultBit`: a build engine's sub-leases hold memory inside a
  ## parent whose own memory is a real figure. Client to daemon only, and
  ## gated: a daemon below this minor refuses both bits, so a client sends
  ## neither, and asks for a sized sub-lease with 0 bytes as before. 36 and
  ## 37 are assigned to other changes, so this number is written out rather
  ## than counted from a neighbour.
const PeakOriginMinor* = 39'u16
  ## The first daemon minor that says WHERE THE CORROBORATED PEAK CAME FROM:
  ## a cap block flagged `DecisionPeakOriginBit` is followed, directly after
  ## P, by a `PeakOrigin` (how many peaks P is the second-largest of, when
  ## its run finished, how it ended). A launcher that finds a declaration
  ## in disagreement with P says so in the same line. Daemon to client, and
  ## gated as `CorroboratedPeakMinor` is: the daemon sets the bit only on a
  ## connection whose client announced this minor, only beside P, and only
  ## when the origin is recorded.
const LeaseWitnessMinor* = 40'u16
  ## The first daemon minor that reads `LeaseRunningMessage.witnessPath`,
  ## and that answers `ReleaseLostLease`, the way out for a lease whose
  ## witness never says that it is empty.
  ## Client to daemon only, and gated: an older daemon refuses a
  ## `LeaseRunning` with bytes it does not know, so a client sends it none
  ## and such a daemon judges a lost lease by its child alone, as before.
const TimeLimitMinor* = 42'u16
  ## The first minor whose `RequestLease` and `OfferCandidates` may carry a
  ## command's TIME LIMIT (`TimeLimitBit`), and whose lease inspection shows
  ## it (`time_limit_millis`). Gated in the client: an older daemon refuses a
  ## requester flag it does not know.
const MemoryFiguresMinor* = 41'u16
  ## The first minor whose `LeaseFinished` may carry the tree's MEMORY
  ## FIGURES (presence bit 10 of the totals block, `FinishMemoryFigures`).
  ## They are recorded and shown, and nothing is sized, capped or admitted by
  ## them. A client sets the bit only towards a daemon at this minor or
  ## above, since an older one refuses an unknown presence bit.
const MaxWitnessPathLen* = 4096
  ## Longer than any path a Linux system call takes (`PATH_MAX`).
const ClientMinorToken* = "rqsp-minor="
  ## The `Hello.desiredCapabilities` token by which a client announces the
  ## protocol minor it decodes (`rqsp-minor=14`): what lets a daemon add
  ## optional trailing blocks to messages it SENDS, which an older client
  ## would refuse (`MemoryCapMinor`). Absent means "an older client": every
  ## daemon reads it as minor 0 for this purpose.
const MaxPressureWaitsPerReport* = 64
  ## The most waits one `PressureReport` carries. A client with more keeps
  ## the rest for its next report; the daemon refuses a longer list, so a
  ## peer cannot make one report cost it unbounded work.
const SubLeaseMinor* = 5'u16
  ## The first daemon minor that understands `RequestSubLease`: a lease
  ## granted from a parent lease rather than from the host ledger. MINOR 5
  ## ANNOUNCES IT, additively and for the same reason minor 1 announced
  ## `DeclarePools`: an older daemon closes the connection on a message kind
  ## it does not know. A client below this minor takes a host lease, which is
  ## what every client did before nested bridges existed.
const RqspHeaderLen* = 24'u16
const MaxCommandStatsIdBytes* = 64
const FrameFlagRequest* = 0x0001'u16
const FrameFlagResponse* = 0x0002'u16
const FrameFlagError* = 0x0004'u16
const DefaultMaxFrameBytes* = 1_048_576'u32
const InspectionPartBytes* = 1_000_000
  ## The most text one part of an inspection answer carries: a frame less
  ## room for the fields around it.
const DefaultMaxInflightRequests* = 32'u32
const DefaultMaxCandidatesPerBatch* = 16'u32
const DefaultMaxLeaseDecisionsPerBatch*: uint32 = 8'u32

proc libraryInfo*(): protocolTypes.LibraryInfo =
  protocolTypes.LibraryInfo(name: libraryName)

proc defaultFlowControlLimits*(): FlowControlLimits =
  FlowControlLimits(
    maxInflightRequests: DefaultMaxInflightRequests,
    maxFrameBytes: DefaultMaxFrameBytes,
    maxCandidatesPerBatch: DefaultMaxCandidatesPerBatch,
    maxLeaseDecisionsPerBatch: DefaultMaxLeaseDecisionsPerBatch
  )

proc defaultCapabilities*(platform: string; transport: string; cpuSlots: MilliCpu;
                          memoryBytes: Bytes): CapabilityRecord =
  CapabilityRecord(
    protocolMajor: RqspProtocolMajor,
    protocolMinor: RqspProtocolMinor,
    platform: platform,
    transport: transport,
    maxFrameBytes: DefaultMaxFrameBytes,
    maxInflightRequests: DefaultMaxInflightRequests,
    cpuSlots: cpuSlots,
    memoryBytes: memoryBytes,
    hardMemoryLimitEnforced: false,
    hardMemoryLimitMode: memoryLimitAdvisory,
    processTelemetry: false,
    memoryPressureAvailable: false,
    memoryPressureRequired: false
  )

proc clientMinorAnnouncement*(minor = RqspProtocolMinor): string =
  ## The `Hello.desiredCapabilities` token announcing the minor this client
  ## decodes (`ClientMinorToken`).
  ClientMinorToken & $minor

proc announcedClientMinor*(desiredCapabilities: string): uint16 =
  ## The minor a client announced in its `Hello`, or 0 when it announced
  ## none (a client older than `MemoryCapMinor`) or wrote something that is
  ## not a minor. Tokens are space separated and read one by one, like the
  ## namespace tokens; a malformed one is ignored rather than refused, since
  ## the only effect of reading it as 0 is that the daemon sends the bytes
  ## an older client expects.
  for token in desiredCapabilities.split(' '):
    if token.len > ClientMinorToken.len and token.startsWith(ClientMinorToken):
      var value = 0'u32
      var ok = true
      for c in token[ClientMinorToken.len .. ^1]:
        if c notin {'0' .. '9'} or value > 65535'u32:
          ok = false
          break
        value = value * 10'u32 + uint32(ord(c) - ord('0'))
      if ok and value <= 65535'u32:
        return uint16(value)
  0'u16

proc messageKindFromWire*(value: uint16; kind: var RqspMessageKind): bool =
  if value < uint16(ord(low(RqspMessageKind))) or value > uint16(ord(high(
      RqspMessageKind))):
    return false
  kind = RqspMessageKind(int(value))
  true

proc encodeFrame*(kind: RqspMessageKind; flags: uint16; requestId: uint64;
                  payload: string): string =
  var w = writer()
  w.data.add(RqspMagic)
  w.writeU16(RqspProtocolMajor)
  w.writeU16(RqspHeaderLen)
  w.writeU16(uint16(ord(kind)))
  w.writeU16(flags)
  w.writeU64(requestId)
  w.writeU32(uint32(payload.len))
  w.data.add(payload)
  w.data

proc decodeFrameHeaderRaw*(bytes: string; header: var FrameHeader;
    kindRaw: var uint16; kindKnown: var bool): bool =
  ## Decode a header whose layout is valid, WHATEVER ITS `msg_type`. On a
  ## kind this build does not know it still returns true, with
  ## ``kindKnown = false``, the wire value in ``kindRaw``, and every other
  ## field of ``header`` filled -- ``messageKind`` excepted, which is then
  ## meaningless. That is what lets a daemon read the frame's payload, answer
  ## its `request_id` with `UnsupportedMessage` and keep the connection,
  ## instead of losing the frame boundary and closing it.
  kindKnown = false
  kindRaw = 0'u16
  if bytes.len != int(RqspHeaderLen):
    return false
  if bytes.substr(0, RqspMagic.len - 1) != RqspMagic:
    return false
  var r = reader(bytes.substr(RqspMagic.len))
  var version: uint16
  var headerLen: uint16
  var flags: uint16
  var requestId: uint64
  var payloadLen: uint32
  var kind = low(RqspMessageKind)
  if not r.readU16(version): return false
  if not r.readU16(headerLen): return false
  if headerLen != RqspHeaderLen: return false
  if not r.readU16(kindRaw): return false
  kindKnown = messageKindFromWire(kindRaw, kind)
  if not r.readU16(flags): return false
  if not r.readU64(requestId): return false
  if not r.readU32(payloadLen): return false
  header = FrameHeader(
    version: version,
    headerLen: headerLen,
    messageKind: kind,
    flags: flags,
    requestId: requestId,
    payloadLen: payloadLen
  )
  true

proc decodeFrameHeader*(bytes: string; header: var FrameHeader): bool =
  ## A header of a kind this build knows. An unknown `msg_type` is refused
  ## here, as it always was; a reader that must survive one uses
  ## ``decodeFrameHeaderRaw``.
  var kindRaw: uint16
  var kindKnown: bool
  var decoded: FrameHeader
  if not decodeFrameHeaderRaw(bytes, decoded, kindRaw, kindKnown):
    return false
  if not kindKnown:
    return false
  header = decoded
  true

proc decodeFrame*(data: string; frame: var RqspFrame): bool =
  if data.len < int(RqspHeaderLen):
    return false
  var header: FrameHeader
  if not decodeFrameHeader(data.substr(0, int(RqspHeaderLen) - 1), header):
    return false
  if data.len != int(RqspHeaderLen) + int(header.payloadLen):
    return false
  frame = RqspFrame(header: header, payload: data.substr(int(RqspHeaderLen)))
  true

proc compatible*(hello: HelloMessage): CompatibilityResult =
  if hello.minProtocolMajor <= RqspProtocolMajor and RqspProtocolMajor <=
      hello.maxProtocolMajor:
    CompatibilityResult(
      compatible: true,
      selectedMajor: RqspProtocolMajor,
      selectedMinor: RqspProtocolMinor,
      diagnostic: okDiagnostic()
    )
  else:
    CompatibilityResult(
      compatible: false,
      selectedMajor: 0'u16,
      selectedMinor: 0'u16,
      diagnostic: diagnostic(
        diagUnsupportedVersion,
        "unsupported RQSP protocol version",
        "daemon supports major " & $RqspProtocolMajor
      )
    )

proc encodeHello*(msg: HelloMessage): string =
  var w = writer()
  w.writeString(msg.clientName)
  w.writeString(msg.clientVersion)
  w.writeU16(msg.minProtocolMajor)
  w.writeU16(msg.maxProtocolMajor)
  w.writeU64(msg.processId)
  w.writeU64(msg.userId)
  w.writeString(msg.desiredCapabilities)
  w.data

proc decodeHello*(payload: string; msg: var HelloMessage): bool =
  var r = reader(payload)
  var clientName: string
  var clientVersion: string
  var minProtocolMajor: uint16
  var maxProtocolMajor: uint16
  var processId: uint64
  var userId: uint64
  var desiredCapabilities: string
  if not r.readString(clientName): return false
  if not r.readString(clientVersion): return false
  if not r.readU16(minProtocolMajor): return false
  if not r.readU16(maxProtocolMajor): return false
  if not r.readU64(processId): return false
  if not r.readU64(userId): return false
  if not r.readString(desiredCapabilities): return false
  if r.remaining != 0: return false
  msg = HelloMessage(
    clientName: clientName,
    clientVersion: clientVersion,
    minProtocolMajor: minProtocolMajor,
    maxProtocolMajor: maxProtocolMajor,
    processId: processId,
    userId: userId,
    desiredCapabilities: desiredCapabilities
  )
  true

proc encodeHelloOk*(msg: HelloOkMessage): string =
  var w = writer()
  w.writeU16(msg.selectedProtocolMajor)
  w.writeU16(msg.selectedProtocolMinor)
  w.writeU64(msg.daemonId)
  w.writeString(msg.daemonVersion)
  w.writeCapabilities(msg.capabilities)
  w.writeU32(msg.flow.maxInflightRequests)
  w.writeU32(msg.flow.maxFrameBytes)
  w.writeU32(msg.flow.maxCandidatesPerBatch)
  w.writeU32(msg.flow.maxLeaseDecisionsPerBatch)
  # THE CONNECTION'S CLASS, only when there is one: a `HelloOk` on the
  # shared socket stays byte-identical to minor 12's, which a minor-12
  # client decodes strictly (no trailing bytes). Only a class socket names
  # a class, and a client that predates class sockets never connects to
  # one.
  #
  # THE DAEMON RUN, only to a client that announced `DaemonRunMinor`: such a
  # client always finds the class string first (empty on the shared
  # socket), then the identifier. An older client is sent the bytes above.
  if msg.sendDaemonRunId:
    w.writeString(msg.connectionClass)
    w.writeU64(msg.daemonRunId)
  elif msg.connectionClass.len > 0:
    w.writeString(msg.connectionClass)
  w.data

proc decodeHelloOk*(payload: string; msg: var HelloOkMessage): bool =
  var r = reader(payload)
  var selectedProtocolMajor: uint16
  var selectedProtocolMinor: uint16
  var daemonId: uint64
  var daemonVersion: string
  var capabilities: CapabilityRecord
  var maxInflightRequests: uint32
  var maxFrameBytes: uint32
  var maxCandidatesPerBatch: uint32
  var maxLeaseDecisionsPerBatch: uint32
  if not r.readU16(selectedProtocolMajor): return false
  if not r.readU16(selectedProtocolMinor): return false
  if not r.readU64(daemonId): return false
  if not r.readString(daemonVersion): return false
  if not r.readCapabilities(capabilities): return false
  if not r.readU32(maxInflightRequests): return false
  if not r.readU32(maxFrameBytes): return false
  if not r.readU32(maxCandidatesPerBatch): return false
  if not r.readU32(maxLeaseDecisionsPerBatch): return false
  var connectionClass = ""
  var daemonRunId = 0'u64
  if r.remaining != 0:
    if not r.readString(connectionClass): return false
    if r.remaining != 0:
      # `DaemonRunMinor`: the class string is written, empty or not, and the
      # run identifier follows it.
      if connectionClass.len > 0 and
          classNameProblem(connectionClass).len > 0: return false
      if not r.readU64(daemonRunId): return false
    else:
      # Before it: written only when there is a class, and only a valid one.
      if classNameProblem(connectionClass).len > 0: return false
  if r.remaining != 0: return false
  msg = HelloOkMessage(
    connectionClass: connectionClass,
    daemonRunId: daemonRunId,
    sendDaemonRunId: daemonRunId != 0'u64,
    selectedProtocolMajor: selectedProtocolMajor,
    selectedProtocolMinor: selectedProtocolMinor,
    daemonId: daemonId,
    daemonVersion: daemonVersion,
    capabilities: capabilities,
    flow: FlowControlLimits(
      maxInflightRequests: maxInflightRequests,
      maxFrameBytes: maxFrameBytes,
      maxCandidatesPerBatch: maxCandidatesPerBatch,
      maxLeaseDecisionsPerBatch: maxLeaseDecisionsPerBatch
    )
  )
  true

proc readSessionPriority(r: var BinaryReader;
    priority: var SessionPriority): bool =
  ## Bounded by THIS build's `high()`: a level a newer peer added is refused
  ## rather than read as some other level.
  var raw: uint32
  if not r.readU32(raw): return false
  if raw > uint32(ord(high(SessionPriority))): return false
  priority = SessionPriority(int(raw))
  true

proc encodeRegisterSession*(msg: RegisterSessionMessage): string =
  var w = writer()
  w.writeString(msg.name)
  w.writeString(msg.version)
  w.writeMetadata(msg.metadata)
  # THE GROUP BLOCK IS OMITTED, NOT EMPTY, WHEN THERE IS NO GROUP. The bytes
  # are then exactly what a client from before session groups sends, which is
  # what lets one sentence -- "no group means the interactive group" -- cover
  # both, and what lets this encoder talk to an older daemon at all.
  # THE SIZING BLOCK FOLLOWS THE GROUP BLOCK, so a registration that
  # declares a project but names no group writes the group block with an
  # empty name. Only a minor-9 daemon is ever sent the sizing block (the
  # client checks), and it reads an empty group name followed by more bytes
  # as "no group".
  # THE CLASS BLOCK FOLLOWS THE SIZING BLOCK, so a registration that names a
  # class writes both earlier blocks, empty where they say nothing (an empty
  # group name, an empty project and entry point). Only a minor-12 daemon is
  # ever sent it (the client checks), and it reads those empty blocks
  # followed by a class as "no group, nothing declared, this class".
  # THE ATTRIBUTION BLOCK FOLLOWS THE CLASS BLOCK, so a registration that
  # states an attribution writes every earlier block, empty where it says
  # nothing (an empty class among them). Only a daemon at
  # `RunAttributionMinor` is ever sent it (the client checks), and it reads
  # an empty class followed by an attribution as "no class".
  let attributed = msg.attribution.workspaceId.len > 0 or
    msg.attribution.gitCommit.len > 0 or msg.attribution.gitBranch.len > 0
  let classed = msg.group.className.len > 0 or attributed
  let sizing = msg.project.len > 0 or msg.entryPoint.len > 0 or classed
  if msg.group.name.len > 0 or sizing:
    w.writeString(msg.group.name)
    w.writeBool(msg.group.priorityPresent)
    w.writeU32(uint32(ord(msg.group.priority)))
    w.writeBool(msg.group.cacheDeadlinePresent)
    w.writeU64(msg.group.cacheDeadlineUnixMillis)
  if sizing:
    w.writeString(msg.project)
    w.writeString(msg.entryPoint)
  if classed:
    w.writeString(msg.group.className)
  if attributed:
    w.writeString(msg.attribution.workspaceId)
    w.writeString(msg.attribution.gitCommit)
    w.writeString(msg.attribution.gitBranch)
  w.data

proc isCommitHex*(value: string): bool =
  ## Whether ``value`` spells a git object id: 40 (SHA-1) or 64 (SHA-256)
  ## lowercase hex digits.
  if value.len != 40 and value.len != 64:
    return false
  for ch in value:
    if ch notin {'0' .. '9', 'a' .. 'f'}:
      return false
  true

proc attributionProblem*(attribution: RunAttribution): string =
  ## Why a daemon would refuse this attribution, or "" if it may be sent:
  ## a workspace id or branch beyond `MaxAttributionBytes` or holding a
  ## control character, or a commit that is not a git object id.
  for (label, value) in [("workspace id", attribution.workspaceId),
                         ("branch", attribution.gitBranch)]:
    if value.len > MaxAttributionBytes:
      return label & " is longer than " & $MaxAttributionBytes & " bytes"
    for ch in value:
      if ord(ch) < 0x20 or ord(ch) == 0x7f:
        return label & " holds a control character"
  if attribution.gitCommit.len > 0 and not isCommitHex(attribution.gitCommit):
    return "commit is not 40 or 64 lowercase hex digits"
  ""

proc decodeRegisterSession*(payload: string;
    msg: var RegisterSessionMessage): bool =
  var r = reader(payload)
  var name: string
  var version: string
  var metadata: DynamicMetadata
  if not r.readString(name): return false
  if not r.readString(version): return false
  if not r.readMetadata(metadata): return false
  var group = SessionGroupDeclaration(priority: sessionPriorityNormal)
  var project = ""
  var entryPoint = ""
  var className = ""
  var attribution = RunAttribution()
  if r.remaining != 0:
    if not r.readString(group.name): return false
    if not r.readBool(group.priorityPresent): return false
    if not r.readSessionPriority(group.priority): return false
    if not r.readBool(group.cacheDeadlinePresent): return false
    if not r.readU64(group.cacheDeadlineUnixMillis): return false
    if r.remaining != 0:
      if not r.readString(project): return false
      if not r.readString(entryPoint): return false
      if project.len > MaxSizingDeclarationBytes or
          entryPoint.len > MaxSizingDeclarationBytes:
        return false
      if r.remaining != 0:
        if not r.readString(className): return false
        if r.remaining != 0:
          # THE ATTRIBUTION BLOCK (`RunAttributionMinor`). An empty class
          # before it is "no class"; an attribution that states nothing,
          # or one the client library would refuse to send, is malformed.
          if not r.readString(attribution.workspaceId): return false
          if not r.readString(attribution.gitCommit): return false
          if not r.readString(attribution.gitBranch): return false
          if attribution.workspaceId.len == 0 and
              attribution.gitCommit.len == 0 and
              attribution.gitBranch.len == 0:
            return false
          if attributionProblem(attribution).len > 0: return false
          if className.len > 0 and classNameProblem(className).len > 0:
            return false
        # An empty class is not something the encoder writes, and a name
        # outside the class-name rule (`classNameProblem`) is refused: the
        # client library refuses to send one.
        elif classNameProblem(className).len > 0: return false
      # A sizing block that declares nothing, with no class after it, is
      # not something the encoder writes.
      elif project.len == 0 and entryPoint.len == 0: return false
    elif group.name.len == 0:
      # A group block that names no group and carries no sizing block after
      # it is not something the encoder writes, so it is a malformed frame
      # rather than a roundabout "no group".
      return false
    if group.name.len == 0:
      group = SessionGroupDeclaration(priority: sessionPriorityNormal)
    group.className = className
  if r.remaining != 0: return false
  msg = RegisterSessionMessage(name: name, version: version, metadata: metadata,
    group: group, project: project, entryPoint: entryPoint,
    attribution: attribution)
  true

proc encodeUpdateSessionGroup*(msg: UpdateSessionGroupMessage): string =
  var w = writer()
  w.writeString(msg.group)
  w.writeBool(msg.priorityPresent)
  w.writeU32(uint32(ord(msg.priority)))
  w.writeU32(uint32(ord(msg.cacheDeadlineChange)))
  w.writeU64(msg.cacheDeadlineUnixMillis)
  w.data

proc decodeUpdateSessionGroup*(payload: string;
    msg: var UpdateSessionGroupMessage): bool =
  var r = reader(payload)
  var decoded: UpdateSessionGroupMessage
  if not r.readString(decoded.group): return false
  if not r.readBool(decoded.priorityPresent): return false
  if not r.readSessionPriority(decoded.priority): return false
  var change: uint32
  if not r.readU32(change): return false
  if change > uint32(ord(high(CacheDeadlineChange))): return false
  decoded.cacheDeadlineChange = CacheDeadlineChange(int(change))
  if not r.readU64(decoded.cacheDeadlineUnixMillis): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeSessionGroupUpdated*(msg: SessionGroupUpdatedMessage): string =
  var w = writer()
  w.writeString(msg.group)
  w.writeU64(msg.ownerUid)
  w.writeU32(uint32(ord(msg.priority)))
  w.writeBool(msg.cacheDeadlinePresent)
  w.writeU64(msg.cacheDeadlineUnixMillis)
  w.writeU32(msg.sessions)
  w.data

proc decodeSessionGroupUpdated*(payload: string;
    msg: var SessionGroupUpdatedMessage): bool =
  var r = reader(payload)
  var decoded: SessionGroupUpdatedMessage
  if not r.readString(decoded.group): return false
  if not r.readU64(decoded.ownerUid): return false
  if not r.readSessionPriority(decoded.priority): return false
  if not r.readBool(decoded.cacheDeadlinePresent): return false
  if not r.readU64(decoded.cacheDeadlineUnixMillis): return false
  if not r.readU32(decoded.sessions): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeSessionRegistered*(msg: SessionRegisteredMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.data

proc decodeSessionRegistered*(payload: string;
    msg: var SessionRegisteredMessage): bool =
  var r = reader(payload)
  var id: uint64
  if not r.readU64(id): return false
  if r.remaining != 0: return false
  msg = SessionRegisteredMessage(sessionId: sessionId(id))
  true

proc encodeCloseSession*(msg: CloseSessionMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.data

proc decodeCloseSession*(payload: string; msg: var CloseSessionMessage): bool =
  var r = reader(payload)
  var id: uint64
  if not r.readU64(id): return false
  if r.remaining != 0: return false
  msg = CloseSessionMessage(sessionId: sessionId(id))
  true

proc encodeSessionClosed*(msg: SessionClosedMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.data

proc decodeSessionClosed*(payload: string;
    msg: var SessionClosedMessage): bool =
  var r = reader(payload)
  var id: uint64
  if not r.readU64(id): return false
  if r.remaining != 0: return false
  msg = SessionClosedMessage(sessionId: sessionId(id))
  true

proc writeClientEstimate(w: var BinaryWriter; estimate: ClientEstimate) =
  ## PRESENCE FIRST, VALUE SECOND, and the presence flag is what the
  ## admission rule is written against. See ``ClientEstimate``.
  w.writeBool(estimate.supplied)
  w.writeU64(estimate.memoryBytes)

proc readClientEstimate(r: var BinaryReader;
    estimate: var ClientEstimate): bool =
  var supplied: bool
  var memoryBytes: uint64
  if not r.readBool(supplied): return false
  if not r.readU64(memoryBytes): return false
  # NOT VALIDATED, NOT CLAMPED, NOT RANGE-CHECKED against anything the
  # daemon knows. A decoder that "corrected" an implausible estimate here
  # would break the pass-through rule below the level the rule is written
  # at, which is exactly how such rules stop holding.
  estimate = ClientEstimate(supplied: supplied, memoryBytes: memoryBytes)
  true

const WidthResizableBit = 1'u32
  ## Bit 0 of a width block's flags. The other bits are reserved: a decoder
  ## ignores them, so a later minor can add a flag an older daemon reads as
  ## absent rather than as a malformed frame.
const WidthAcceptsReclaimedBit = 2'u32
  ## Bit 1: ``WidthRange.acceptsReclaimed`` (``ReclaimedGrantsMinor``).
const WidthIoChoiceShift = 2'u32
const WidthIoChoiceMask = 3'u32 shl WidthIoChoiceShift
  ## Bits 2-3 of a width block's flags (`IoMinor`): who chose the I/O class.
  ## 0 nobody, 1 declared, 2 learned `normal`, 3 learned `io-heavy`. An
  ## older daemon ignores them, as it does every reserved flag.
const WidthMemoryPerSlotBit = 16'u32
  ## Bit 4 (`MemoryPerSlotMinor`): ``WidthRange.memoryPerSlot``.
const WidthPreferredDefaultBit = 32'u32
  ## Bit 5 (`LearnedWidthMinor`): ``WidthRange.preferredDefault``.
const DecisionReclaimedBit = 1'u32
  ## Bit 0 of a decision's flags (the trailing block of a decision batch,
  ## and the trailing word of ``LeaseGranted``): a reclaimed grant. Other
  ## bits are reserved and ignored by the decoder.
const DecisionCapProvenanceBit = 4'u32
  ## Bit 2 of a decision's flags (`CapProvenanceMinor`): its cap block is
  ## followed by the provenance of the largest successful peak.
const DecisionCapKillBit = 8'u32
  ## Bit 3 of a decision's flags (`WarnFirstMinor`): its cap block is
  ## followed by the kill figure, after the provenance when bit 2 is set.
const DecisionCorroboratedPeakBit = 16'u32
  ## Bit 4 of a decision's flags (`CorroboratedPeakMinor`): its cap block is
  ## followed by the command's corroborated peak, after the kill figure when
  ## bit 3 is set.
const DecisionPeakOriginBit = 32'u32
  ## Bit 5 of a decision's flags (`PeakOriginMinor`): the corroborated peak
  ## is followed by where it came from. Never set without bit 4.
const DecisionMemoryCapBit = 2'u32
  ## Bit 1 of a decision's flags (`MemoryCapMinor`): the decision carries a
  ## memory-cap block, which follows the flags (after the flags word of
  ## ``LeaseGranted``; after the batch's flags block, one block per flagged
  ## decision in decision order). An older decoder ignores the bit but
  ## refuses the bytes after it, which is why the daemon sets it only for a
  ## client that announced `MemoryCapMinor` (`ClientMinorToken`).

proc writeGrantMemoryCap(w: var BinaryWriter; cap: GrantMemoryCap) =
  ## The grant's cap block: the cap, its basis, the command's largest
  ## successful peak, the factor the daemon applied and the machine's memory
  ## budget the cap was clamped to.
  w.writeU64(cap.capBytes)
  w.writeU8(uint8(ord(cap.basis)))
  w.writeU64(cap.previousMaxBytes)
  w.writeU32(cap.factorMilli)
  w.writeU64(cap.budgetBytes)

proc writeCapProvenance(w: var BinaryWriter; cap: GrantMemoryCap) =
  ## After the cap block, when flagged `DecisionCapProvenanceBit`.
  w.writeU64(cap.previousMaxUnixMillis)
  w.writeString(cap.previousMaxSession)

proc readCapProvenance(r: var BinaryReader; cap: var GrantMemoryCap): bool =
  if not r.readU64(cap.previousMaxUnixMillis): return false
  if not r.readString(cap.previousMaxSession): return false
  cap.provenanceKnown = true
  true

proc readCapKill(r: var BinaryReader; cap: var GrantMemoryCap): bool =
  ## After the cap block (and the provenance), when flagged
  ## `DecisionCapKillBit`. A kill figure of 0 is not one: the bit says K is
  ## present, so 0 bytes spell no grant.
  if not r.readU64(cap.killBytes): return false
  cap.killBytes > 0'u64

proc readCorroboratedPeak(r: var BinaryReader; cap: var GrantMemoryCap): bool =
  ## After the cap block (and the provenance and the kill figure), when
  ## flagged `DecisionCorroboratedPeakBit`. A P of 0 is not one: the bit
  ## says P is present, so 0 bytes spell no grant.
  if not r.readU64(cap.corroboratedPeakBytes): return false
  cap.corroboratedPeakBytes > 0'u64

proc carriesPeakOrigin(cap: GrantMemoryCap): bool =
  ## Whether a grant's cap block is followed by the origin of P: only beside
  ## P, and only when it is recorded.
  cap.known and cap.corroboratedPeakBytes > 0'u64 and
    cap.corroboratedPeakOrigin.ending != reNotRecorded

proc writePeakOrigin(w: var BinaryWriter; origin: PeakOrigin) =
  ## After P, when flagged `DecisionPeakOriginBit`.
  w.writeU32(origin.windowPeaks)
  w.writeU64(origin.unixMillis)
  w.writeU8(uint8(ord(origin.ending)))
  w.writeU32(origin.endingCode)

proc readPeakOrigin(r: var BinaryReader; cap: var GrantMemoryCap): bool =
  ## Inverse of `writePeakOrigin`. An origin without a P, of no peaks, or
  ## with an ending that is none of the three spells no grant.
  var ending: uint8
  if cap.corroboratedPeakBytes == 0'u64: return false
  if not r.readU32(cap.corroboratedPeakOrigin.windowPeaks): return false
  if not r.readU64(cap.corroboratedPeakOrigin.unixMillis): return false
  if not r.readU8(ending): return false
  if not r.readU32(cap.corroboratedPeakOrigin.endingCode): return false
  if ending == 0'u8 or ending > uint8(ord(high(RunEnding))): return false
  cap.corroboratedPeakOrigin.ending = RunEnding(int(ending))
  cap.corroboratedPeakOrigin.windowPeaks > 0'u32

proc readGrantMemoryCap(r: var BinaryReader; cap: var GrantMemoryCap): bool =
  ## Structural, plus the one fact about the bytes a client must be able to
  ## rely on: a GRANT's basis is one the daemon decides (`learned`,
  ## `declared`, `budget`). `run-size` and `run-lifted` are the launcher's
  ## own and never come from a daemon; bytes naming one spell no grant.
  var basisRaw: uint8
  var decoded = GrantMemoryCap(known: true)
  if not r.readU64(decoded.capBytes): return false
  if not r.readU8(basisRaw): return false
  if basisRaw notin [uint8(ord(mcbLearned)), uint8(ord(mcbDeclared)),
      uint8(ord(mcbBudget))]:
    return false
  decoded.basis = MemoryCapBasis(int(basisRaw))
  if not r.readU64(decoded.previousMaxBytes): return false
  if not r.readU32(decoded.factorMilli): return false
  if not r.readU64(decoded.budgetBytes): return false
  cap = decoded
  true

proc writeWidthFields(w: var BinaryWriter; width: WidthRange) =
  w.writeU32(width.minMilli)
  w.writeU32(width.preferredMilli)
  var flags = 0'u32
  if width.resizable: flags = flags or WidthResizableBit
  if width.acceptsReclaimed: flags = flags or WidthAcceptsReclaimedBit
  if width.memoryPerSlot: flags = flags or WidthMemoryPerSlotBit
  if width.preferredDefault: flags = flags or WidthPreferredDefaultBit
  let choice =
    case width.ioChoice
    of icNone: 0'u32
    of icDeclared: 1'u32
    of icLearned: (if width.learnedIoClass == ioNormal: 2'u32 else: 3'u32)
  w.writeU32(flags or (choice shl WidthIoChoiceShift))

proc readWidthFields(r: var BinaryReader; width: var WidthRange): bool =
  ## Structural only. Whether the range is well formed (non-zero minimum,
  ## minimum <= preferred) is the daemon's to answer with a diagnostic the
  ## client can show, not a frame it cannot read.
  var flags: uint32
  if not r.readU32(width.minMilli): return false
  if not r.readU32(width.preferredMilli): return false
  if not r.readU32(flags): return false
  width.present = true
  width.resizable = (flags and WidthResizableBit) != 0'u32
  width.acceptsReclaimed = (flags and WidthAcceptsReclaimedBit) != 0'u32
  width.memoryPerSlot = (flags and WidthMemoryPerSlotBit) != 0'u32
  width.preferredDefault = (flags and WidthPreferredDefaultBit) != 0'u32
  case (flags and WidthIoChoiceMask) shr WidthIoChoiceShift
  of 1'u32: width.ioChoice = icDeclared
  of 2'u32:
    width.ioChoice = icLearned
    width.learnedIoClass = ioNormal
  of 3'u32:
    width.ioChoice = icLearned
    width.learnedIoClass = ioHeavy
  else: width.ioChoice = icNone
  true

proc encodeLeaseRequest*(msg: LeaseRequestMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeString(msg.label)
  w.writeBytes(msg.commandStatsId)
  w.writeResourceVector(msg.resources)
  w.writeDeadline(msg.deadline)
  w.writeU32(uint32(ord(msg.priority)))
  w.writeU32(uint32(ord(msg.purpose)))
  w.writeMetadata(msg.metadata)
  w.writeClientEstimate(msg.estimate)
  # THE REQUESTER FLAGS WORD (`DaemonRunMinor`) follows the width block, so
  # the width block is written whenever it is: a request with one CPU value
  # writes that value at both ends, which every daemon reads as that value.
  let anyFlag = msg.recordRequester or msg.expectedMemory.present or
    msg.stateDependentPeak or msg.memoryIsDefault or msg.timeLimitMillis > 0'u64
  if msg.width.present or anyFlag:
    let width =
      if msg.width.present: msg.width
      else: WidthRange(present: true, minMilli: msg.resources.cpu.value,
        preferredMilli: msg.resources.cpu.value)
    w.writeWidthFields(width)
  # A request with no flag set writes no word, so its bytes are those of a
  # request from before the word existed.
  if anyFlag:
    var flags = 0'u32
    if msg.recordRequester: flags = flags or RequesterRecordBit
    if msg.expectedMemory.present: flags = flags or ExpectedMemoryBit
    if msg.stateDependentPeak: flags = flags or StateDependentPeakBit
    if msg.memoryIsDefault: flags = flags or MemoryIsDefaultBit
    if msg.timeLimitMillis > 0'u64: flags = flags or TimeLimitBit
    w.writeU32(flags)
  # The expected peak (`ExpectedMemoryMinor`) follows the flags word that
  # announces it.
  if msg.expectedMemory.present:
    w.writeU64(msg.expectedMemory.bytes)
  if msg.timeLimitMillis > 0'u64:
    w.writeU64(msg.timeLimitMillis)
  w.data

proc wireStatsId*(raw: string): string =
  ## A command stats id as the daemon takes it from a request: each byte
  ## that does not start a valid UTF-8 sequence becomes U+FFFD, and the
  ## result is cut to `MaxCommandStatsIdBytes` before the character the cap
  ## would split. The id is a grouping hint, so neither fails a request;
  ## two ids that differ only in such bytes, or past the cap, group as one.
  result = repairedUtf8(raw)
  if result.len > MaxCommandStatsIdBytes:
    result.setLen(utf8Cut(result, MaxCommandStatsIdBytes))

proc decodeLeaseRequest*(payload: string; msg: var LeaseRequestMessage): bool =
  var r = reader(payload)
  var id: uint64
  var label: string
  var commandStatsId: string
  var resources: ResourceVector
  var deadline: Deadline
  var priorityRaw: uint32
  var purposeRaw: uint32
  var metadata: DynamicMetadata
  if not r.readU64(id): return false
  if not r.readString(label): return false
  if not r.readBytes(commandStatsId): return false
  # ``commandStatsId`` is a best-effort stats-grouping hint, not a load-bearing
  # field. An over-long value (e.g. a caller that defaults it to a long, unique
  # action id) must NOT hard-fail the decode: in the batched ``OfferCandidates``
  # message that would reject the WHOLE batch and stall the caller's entire
  # build over one non-essential field — and it is asymmetric with ``label``,
  # which carries no length cap. ``readBytes`` has already consumed the full
  # field, so truncating to the cap here is frame-alignment-safe. Nor does
  # a byte that is not UTF-8 fail it: the id is repaired (`wireStatsId`).
  commandStatsId = wireStatsId(commandStatsId)
  if not r.readResourceVector(resources): return false
  if not r.readDeadline(deadline): return false
  if not r.readU32(priorityRaw): return false
  if priorityRaw > uint32(ord(high(PriorityClass))): return false
  if not r.readU32(purposeRaw): return false
  if purposeRaw > uint32(ord(high(LeasePurpose))): return false
  if not r.readMetadata(metadata): return false
  # THE FIELD IS OPTIONAL ON THE WIRE, WHICH IS WHAT A MINOR BUMP PROMISED.
  #
  # The query interface added `ClientEstimate` to this message and shipped it as protocol
  # MINOR 4 with a comment calling the change purely additive — while the
  # decoder read the field unconditionally and then rejected the frame for
  # having no trailing bytes. A genuinely older client's payload therefore
  # FAILED to decode, and the version number said otherwise. In-tree the
  # defect was invisible, because client and daemon build from one source
  # tree; what was wrong was the CLAIM, and a version number that overstates
  # compatibility is worse than one that understates it, because the party it
  # misleads is the one that cannot see this code.
  #
  # An absent field takes the NOT-SUPPLIED branch, which is byte-identical in
  # effect to the earlier `effectiveResources` body: the daemon's learned
  # estimate is the fallback, exactly as it was before the field existed. So
  # this is a decoder change and not a semantic one.
  var estimate = ClientEstimate(supplied: false, memoryBytes: 0'u64)
  if r.remaining != 0:
    if not r.readClientEstimate(estimate): return false
  # The width block follows the estimate, optional for the same reason: a
  # request from before negotiated widths ends here and asks for exactly
  # its CPU field.
  var width: WidthRange
  if r.remaining != 0:
    if not r.readWidthFields(width): return false
  var recordRequester = false
  var stateDependentPeak = false
  var memoryIsDefault = false
  var expectedMemory = ExpectedMemory(present: false, bytes: 0'u64)
  var timeLimitMillis = 0'u64
  if r.remaining != 0:
    var flags: uint32
    if not r.readU32(flags): return false
    if (flags and not KnownRequesterFlags) != 0'u32: return false
    recordRequester = (flags and RequesterRecordBit) != 0'u32
    stateDependentPeak = (flags and StateDependentPeakBit) != 0'u32
    memoryIsDefault = (flags and MemoryIsDefaultBit) != 0'u32
    # The bit promises the u64 after the word: a frame that sets it and
    # ends here is malformed, not a request without a hint.
    if (flags and ExpectedMemoryBit) != 0'u32:
      expectedMemory.present = true
      if not r.readU64(expectedMemory.bytes): return false
    if (flags and TimeLimitBit) != 0'u32:
      if not r.readU64(timeLimitMillis): return false
      if timeLimitMillis == 0'u64: return false
  if r.remaining != 0: return false
  msg = LeaseRequestMessage(
    recordRequester: recordRequester,
    expectedMemory: expectedMemory,
    stateDependentPeak: stateDependentPeak,
    memoryIsDefault: memoryIsDefault,
    timeLimitMillis: timeLimitMillis,
    sessionId: sessionId(id),
    label: label,
    commandStatsId: commandStatsId,
    resources: resources,
    deadline: deadline,
    priority: PriorityClass(int(priorityRaw)),
    purpose: LeasePurpose(int(purposeRaw)),
    metadata: metadata,
    estimate: estimate,
    width: width
  )
  true

proc writeLeaseCandidate(w: var BinaryWriter; candidate: LeaseCandidate) =
  w.writeU64(candidate.clientCandidateId)
  w.writeString(candidate.label)
  w.writeBytes(candidate.commandStatsId)
  w.writeResourceVector(candidate.resources)
  w.writeDeadline(candidate.deadline)
  w.writeU32(uint32(ord(candidate.priority)))
  w.writeU32(uint32(ord(candidate.purpose)))
  w.writeMetadata(candidate.metadata)
  w.writeClientEstimate(candidate.estimate)

proc readLeaseCandidate(r: var BinaryReader;
    candidate: var LeaseCandidate): bool =
  var clientCandidateId: uint64
  var label: string
  var commandStatsId: string
  var resources: ResourceVector
  var deadline: Deadline
  var priorityRaw: uint32
  var purposeRaw: uint32
  var metadata: DynamicMetadata
  if not r.readU64(clientCandidateId): return false
  if not r.readString(label): return false
  if not r.readBytes(commandStatsId): return false
  # ``commandStatsId`` is a best-effort stats-grouping hint, not a load-bearing
  # field. An over-long value (e.g. a caller that defaults it to a long, unique
  # action id) must NOT hard-fail the decode: in the batched ``OfferCandidates``
  # message that would reject the WHOLE batch and stall the caller's entire
  # build over one non-essential field — and it is asymmetric with ``label``,
  # which carries no length cap. ``readBytes`` has already consumed the full
  # field, so truncating to the cap here is frame-alignment-safe. Nor does
  # a byte that is not UTF-8 fail it: the id is repaired (`wireStatsId`).
  commandStatsId = wireStatsId(commandStatsId)
  if not r.readResourceVector(resources): return false
  if not r.readDeadline(deadline): return false
  if not r.readU32(priorityRaw): return false
  if priorityRaw > uint32(ord(high(PriorityClass))): return false
  if not r.readU32(purposeRaw): return false
  if purposeRaw > uint32(ord(high(LeasePurpose))): return false
  if not r.readMetadata(metadata): return false
  var estimate: ClientEstimate
  if not r.readClientEstimate(estimate): return false
  candidate = LeaseCandidate(
    clientCandidateId: clientCandidateId,
    label: label,
    commandStatsId: commandStatsId,
    resources: resources,
    deadline: deadline,
    priority: PriorityClass(int(priorityRaw)),
    purpose: LeasePurpose(int(purposeRaw)),
    metadata: metadata,
    estimate: estimate
  )
  true

proc encodeRequestSubLease*(msg: RequestSubLeaseMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.parentLeaseId.value)
  w.writeU64(msg.clientCandidateId)
  w.writeString(msg.label)
  w.writeBytes(msg.commandStatsId)
  w.writeU32(msg.cpuMinMilli)
  w.writeU32(msg.cpuPreferredMilli)
  w.writeU64(msg.memoryBytes)
  # The parent's daemon run (`DaemonRunMinor`), only to a daemon that reads
  # it: an older one refuses trailing bytes.
  if msg.sendParentRunId:
    w.writeU64(msg.parentRunId)
    # The flags word (`FreeMemoryClampMinor`), only when a bit is set: a
    # daemon below that minor refuses trailing bytes, so a client sets a
    # bit only for a daemon at it.
    var flags = 0'u32
    if msg.memoryClampable: flags = flags or SubLeaseMemoryClampBit
    if msg.memorySized: flags = flags or SubLeaseSizedBit
    if flags != 0'u32:
      w.writeU32(flags)
  w.data

proc decodeRequestSubLease*(payload: string;
    msg: var RequestSubLeaseMessage): bool =
  ## Structural decode only. Whether the range is well formed (non-zero
  ## minimum, minimum <= preferred) is the daemon's to answer, with a
  ## diagnostic the client can show, not a frame it cannot read.
  var r = reader(payload)
  var decoded: RequestSubLeaseMessage
  var sessionRaw, parentRaw: uint64
  if not r.readU64(sessionRaw): return false
  if not r.readU64(parentRaw): return false
  if not r.readU64(decoded.clientCandidateId): return false
  if not r.readString(decoded.label): return false
  if not r.readBytes(decoded.commandStatsId): return false
  # Repaired and truncated, not refused, for the reason
  # `decodeLeaseRequest` gives.
  decoded.commandStatsId = wireStatsId(decoded.commandStatsId)
  if not r.readU32(decoded.cpuMinMilli): return false
  if not r.readU32(decoded.cpuPreferredMilli): return false
  if not r.readU64(decoded.memoryBytes): return false
  if r.remaining != 0:
    if not r.readU64(decoded.parentRunId): return false
    decoded.sendParentRunId = true
  if r.remaining != 0:
    # The flags word: every bit this build does not read is refused, so a
    # newer client's flag is never silently dropped.
    var flags: uint32
    if not r.readU32(flags): return false
    if (flags and not KnownSubLeaseFlags) != 0'u32: return false
    decoded.memoryClampable = (flags and SubLeaseMemoryClampBit) != 0'u32
    decoded.memorySized = (flags and SubLeaseSizedBit) != 0'u32
    # "Wait for this much" and "never wait for memory" at once.
    if decoded.memoryClampable and decoded.memorySized: return false
  if r.remaining != 0: return false
  decoded.sessionId = sessionId(sessionRaw)
  decoded.parentLeaseId = leaseId(parentRaw)
  msg = decoded
  true

proc encodeCandidateOffer*(msg: CandidateOfferMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU32(uint32(msg.candidates.len))
  for candidate in msg.candidates:
    w.writeLeaseCandidate(candidate)
  # THE WIDTH BLOCK, after the last candidate: a list cannot carry a
  # trailing field per element, so the ranges travel as one parallel list,
  # written only when some candidate has one. Without it the offer is
  # byte-identical to one from before ranges existed.
  var anyRange = false
  var anyRecord = false
  var anyExpected = false
  var anyStateDependent = false
  var anyDefault = false
  var anyTimeLimit = false
  for candidate in msg.candidates:
    if candidate.width.present:
      anyRange = true
    if candidate.recordRequester:
      anyRecord = true
    if candidate.expectedMemory.present:
      anyExpected = true
    if candidate.stateDependentPeak:
      anyStateDependent = true
    if candidate.memoryIsDefault:
      anyDefault = true
    if candidate.timeLimitMillis > 0'u64:
      anyTimeLimit = true
  # The requester flags block (`DaemonRunMinor`) follows the width block,
  # which is then written too; the expected-peak block (`ExpectedMemoryMinor`)
  # follows the flags block, which is then written too.
  let anyFlags = anyRecord or anyExpected or anyStateDependent or
    anyDefault or anyTimeLimit
  if anyRange or anyFlags:
    w.writeU32(uint32(msg.candidates.len))
    for candidate in msg.candidates:
      if candidate.width.present:
        w.writeWidthFields(candidate.width)
      else:
        # A fixed candidate in a ranged offer: its own CPU, both ends.
        w.writeWidthFields(WidthRange(present: true,
          minMilli: candidate.resources.cpu.value,
          preferredMilli: candidate.resources.cpu.value))
  if anyFlags:
    w.writeU32(uint32(msg.candidates.len))
    for candidate in msg.candidates:
      var flags = 0'u32
      if candidate.recordRequester: flags = flags or RequesterRecordBit
      if candidate.expectedMemory.present: flags = flags or ExpectedMemoryBit
      if candidate.stateDependentPeak: flags = flags or StateDependentPeakBit
      if candidate.memoryIsDefault: flags = flags or MemoryIsDefaultBit
      if candidate.timeLimitMillis > 0'u64: flags = flags or TimeLimitBit
      w.writeU32(flags)
  if anyExpected:
    w.writeU32(uint32(msg.candidates.len))
    for candidate in msg.candidates:
      w.writeU64(if candidate.expectedMemory.present:
        candidate.expectedMemory.bytes else: 0'u64)
  if anyTimeLimit:
    w.writeU32(uint32(msg.candidates.len))
    for candidate in msg.candidates:
      w.writeU64(candidate.timeLimitMillis)
  w.data

proc decodeCandidateOffer*(payload: string;
    msg: var CandidateOfferMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var count: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readU32(count): return false
  var candidates: seq[LeaseCandidate] = @[]
  for _ in 0 ..< count:
    var candidate: LeaseCandidate
    if not r.readLeaseCandidate(candidate): return false
    candidates.add(candidate)
  if r.remaining != 0:
    var widths: uint32
    if not r.readU32(widths): return false
    # One entry per candidate or the block is malformed: a shorter list
    # would leave which candidate a range belongs to to guesswork.
    if widths != count: return false
    for i in 0 ..< candidates.len:
      if not r.readWidthFields(candidates[i].width): return false
  var anyExpected = false
  var limited: seq[bool] = @[]
  if r.remaining != 0:
    var flagged: uint32
    if not r.readU32(flagged): return false
    if flagged != count: return false
    for i in 0 ..< candidates.len:
      var flags: uint32
      if not r.readU32(flags): return false
      if (flags and not KnownRequesterFlags) != 0'u32: return false
      candidates[i].recordRequester = (flags and RequesterRecordBit) != 0'u32
      candidates[i].stateDependentPeak =
        (flags and StateDependentPeakBit) != 0'u32
      candidates[i].memoryIsDefault = (flags and MemoryIsDefaultBit) != 0'u32
      limited.add((flags and TimeLimitBit) != 0'u32)
      if (flags and ExpectedMemoryBit) != 0'u32:
        candidates[i].expectedMemory.present = true
        anyExpected = true
  # The expected-peak block is REQUIRED when any candidate set the bit, and
  # must not appear otherwise: the strict trailing-bytes check below refuses
  # it then, as it refuses every unannounced block.
  if anyExpected:
    var expectedCount: uint32
    if not r.readU32(expectedCount): return false
    if expectedCount != count: return false
    for i in 0 ..< candidates.len:
      var bytes: uint64
      if not r.readU64(bytes): return false
      if candidates[i].expectedMemory.present:
        candidates[i].expectedMemory.bytes = bytes
      elif bytes != 0'u64:
        # A figure for a candidate whose bit is clear says two things at
        # once; refuse it rather than pick one.
        return false
  # The time limits, by the same rule: the list is there exactly when some
  # candidate set the bit, with a figure for those and 0 for the others.
  if true in limited:
    var limits: uint32
    if not r.readU32(limits): return false
    if limits != count: return false
    for i in 0 ..< candidates.len:
      if not r.readU64(candidates[i].timeLimitMillis): return false
      if (candidates[i].timeLimitMillis > 0'u64) != limited[i]: return false
  if r.remaining != 0: return false
  msg = CandidateOfferMessage(sessionId: sessionId(sessionRaw),
      candidates: candidates)
  true

proc encodeLeaseDecisionBatch*(msg: LeaseDecisionBatchMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU32(uint32(msg.decisions.len))
  for decision in msg.decisions:
    w.writeU64(decision.clientCandidateId)
    w.writeU64(decision.leaseId.value)
    w.writeU32(uint32(ord(decision.kind)))
    w.writeResourceVector(decision.resources)
    w.writeDiagnostic(decision.diagnostic)
  # THE FLAGS BLOCK, after the last decision, only when some decision is a
  # reclaimed grant or carries a memory cap: a list cannot carry a trailing
  # field per element, and without the block the batch is byte-identical to
  # minor 7. The cap blocks follow it, one per decision whose flags say so,
  # in decision order. Whether a decision carries a cap is the DAEMON's
  # choice, made per connection (`DecisionMemoryCapBit`): this encoder
  # writes whatever it is given.
  var anyFlags = false
  for decision in msg.decisions:
    if decision.reclaimed or decision.memoryCap.known:
      anyFlags = true
  if anyFlags:
    w.writeU32(uint32(msg.decisions.len))
    for decision in msg.decisions:
      var flags = 0'u32
      if decision.reclaimed: flags = flags or DecisionReclaimedBit
      if decision.memoryCap.known: flags = flags or DecisionMemoryCapBit
      if decision.memoryCap.known and decision.memoryCap.provenanceKnown:
        flags = flags or DecisionCapProvenanceBit
      if decision.memoryCap.known and decision.memoryCap.killBytes > 0'u64:
        flags = flags or DecisionCapKillBit
      if decision.memoryCap.known and
          decision.memoryCap.corroboratedPeakBytes > 0'u64:
        flags = flags or DecisionCorroboratedPeakBit
      if decision.memoryCap.carriesPeakOrigin:
        flags = flags or DecisionPeakOriginBit
      w.writeU32(flags)
    for decision in msg.decisions:
      if decision.memoryCap.known:
        w.writeGrantMemoryCap(decision.memoryCap)
        if decision.memoryCap.provenanceKnown:
          w.writeCapProvenance(decision.memoryCap)
        if decision.memoryCap.killBytes > 0'u64:
          w.writeU64(decision.memoryCap.killBytes)
        if decision.memoryCap.corroboratedPeakBytes > 0'u64:
          w.writeU64(decision.memoryCap.corroboratedPeakBytes)
        if decision.memoryCap.carriesPeakOrigin:
          w.writePeakOrigin(decision.memoryCap.corroboratedPeakOrigin)
  w.data

proc decodeLeaseDecisionBatch*(payload: string;
    msg: var LeaseDecisionBatchMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var count: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readU32(count): return false
  var decisions: seq[LeaseDecision] = @[]
  for _ in 0 ..< count:
    var clientCandidateId: uint64
    var leaseRaw: uint64
    var kindRaw: uint32
    var resources: ResourceVector
    var diagnostic: Diagnostic
    if not r.readU64(clientCandidateId): return false
    if not r.readU64(leaseRaw): return false
    if not r.readU32(kindRaw): return false
    if kindRaw > uint32(ord(high(LeaseDecisionKind))): return false
    if not r.readResourceVector(resources): return false
    if not r.readDiagnostic(diagnostic): return false
    decisions.add(LeaseDecision(
      clientCandidateId: clientCandidateId,
      leaseId: leaseId(leaseRaw),
      kind: LeaseDecisionKind(int(kindRaw)),
      resources: resources,
      diagnostic: diagnostic
    ))
  if r.remaining != 0:
    var flagsCount: uint32
    if not r.readU32(flagsCount): return false
    # One entry per decision or the block is malformed: which decision a
    # flag belongs to must not be guesswork.
    if flagsCount != count: return false
    var capped: seq[(int, bool, bool, bool, bool)] = @[]
    for i in 0 ..< decisions.len:
      var flags: uint32
      if not r.readU32(flags): return false
      decisions[i].reclaimed = (flags and DecisionReclaimedBit) != 0'u32
      if (flags and DecisionMemoryCapBit) != 0'u32:
        capped.add((i, (flags and DecisionCapProvenanceBit) != 0'u32,
          (flags and DecisionCapKillBit) != 0'u32,
          (flags and DecisionCorroboratedPeakBit) != 0'u32,
          (flags and DecisionPeakOriginBit) != 0'u32))
    for (i, provenance, kill, peak, origin) in capped:
      if not r.readGrantMemoryCap(decisions[i].memoryCap): return false
      if provenance and not r.readCapProvenance(decisions[
          i].memoryCap): return false
      if kill and not r.readCapKill(decisions[i].memoryCap): return false
      if peak and not r.readCorroboratedPeak(decisions[
          i].memoryCap): return false
      if origin and not r.readPeakOrigin(decisions[i].memoryCap): return false
  if r.remaining != 0: return false
  msg = LeaseDecisionBatchMessage(sessionId: sessionId(sessionRaw),
      decisions: decisions)
  true

proc encodeGrantNext*(msg: GrantNextMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.data

proc decodeGrantNext*(payload: string; msg: var GrantNextMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  if not r.readU64(sessionRaw): return false
  if r.remaining != 0: return false
  msg = GrantNextMessage(sessionId: sessionId(sessionRaw))
  true

proc encodeLeaseGranted*(msg: LeaseGrantedMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeResourceVector(msg.resources)
  # Only for a reclaimed grant (``ReclaimedGrantsMinor``) or one carrying a
  # memory cap (``MemoryCapMinor``); otherwise the message is byte-identical
  # to minor 7. The cap block follows the word.
  var flags = 0'u32
  if msg.reclaimed: flags = flags or DecisionReclaimedBit
  if msg.memoryCap.known: flags = flags or DecisionMemoryCapBit
  if msg.memoryCap.known and msg.memoryCap.provenanceKnown:
    flags = flags or DecisionCapProvenanceBit
  if msg.memoryCap.known and msg.memoryCap.killBytes > 0'u64:
    flags = flags or DecisionCapKillBit
  if msg.memoryCap.known and msg.memoryCap.corroboratedPeakBytes > 0'u64:
    flags = flags or DecisionCorroboratedPeakBit
  if msg.memoryCap.carriesPeakOrigin:
    flags = flags or DecisionPeakOriginBit
  if flags != 0'u32:
    w.writeU32(flags)
  if msg.memoryCap.known:
    w.writeGrantMemoryCap(msg.memoryCap)
    if msg.memoryCap.provenanceKnown:
      w.writeCapProvenance(msg.memoryCap)
    if msg.memoryCap.killBytes > 0'u64:
      w.writeU64(msg.memoryCap.killBytes)
    if msg.memoryCap.corroboratedPeakBytes > 0'u64:
      w.writeU64(msg.memoryCap.corroboratedPeakBytes)
    if msg.memoryCap.carriesPeakOrigin:
      w.writePeakOrigin(msg.memoryCap.corroboratedPeakOrigin)
  w.data

proc decodeLeaseGranted*(payload: string; msg: var LeaseGrantedMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  var resources: ResourceVector
  var flags = 0'u32
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readResourceVector(resources): return false
  var memoryCap = GrantMemoryCap(known: false)
  if r.remaining != 0:
    if not r.readU32(flags): return false
    if (flags and DecisionMemoryCapBit) != 0'u32:
      if not r.readGrantMemoryCap(memoryCap): return false
      if (flags and DecisionCapProvenanceBit) != 0'u32 and
          not r.readCapProvenance(memoryCap): return false
      if (flags and DecisionCapKillBit) != 0'u32 and
          not r.readCapKill(memoryCap): return false
      if (flags and DecisionCorroboratedPeakBit) != 0'u32 and
          not r.readCorroboratedPeak(memoryCap): return false
      if (flags and DecisionPeakOriginBit) != 0'u32 and
          not r.readPeakOrigin(memoryCap): return false
  if r.remaining != 0: return false
  msg = LeaseGrantedMessage(
    sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw),
    resources: resources,
    reclaimed: (flags and DecisionReclaimedBit) != 0'u32,
    memoryCap: memoryCap
  )
  true

proc encodeLeaseDenied*(msg: LeaseDeniedMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeDiagnostic(msg.diagnostic)
  w.data

proc decodeLeaseDenied*(payload: string; msg: var LeaseDeniedMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var diagnostic: Diagnostic
  if not r.readU64(sessionRaw): return false
  if not r.readDiagnostic(diagnostic): return false
  if r.remaining != 0: return false
  msg = LeaseDeniedMessage(sessionId: sessionId(sessionRaw),
      diagnostic: diagnostic)
  true

proc encodeReleaseLease*(msg: ReleaseLeaseMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.data

proc decodeReleaseLease*(payload: string; msg: var ReleaseLeaseMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if r.remaining != 0: return false
  msg = ReleaseLeaseMessage(sessionId: sessionId(sessionRaw), leaseId: leaseId(leaseRaw))
  true

proc encodeLeaseReleased*(msg: LeaseReleasedMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.data

proc decodeLeaseReleased*(payload: string;
    msg: var LeaseReleasedMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if r.remaining != 0: return false
  msg = LeaseReleasedMessage(sessionId: sessionId(sessionRaw), leaseId: leaseId(leaseRaw))
  true

proc encodeLeaseStarting*(msg: LeaseStartingMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.data

proc decodeLeaseStarting*(payload: string;
    msg: var LeaseStartingMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if r.remaining != 0: return false
  msg = LeaseStartingMessage(sessionId: sessionId(sessionRaw), leaseId: leaseId(leaseRaw))
  true

proc encodeLeaseStartingAck*(msg: LeaseStartingAckMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.data

proc decodeLeaseStartingAck*(payload: string;
    msg: var LeaseStartingAckMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if r.remaining != 0: return false
  msg = LeaseStartingAckMessage(sessionId: sessionId(sessionRaw),
      leaseId: leaseId(leaseRaw))
  true

proc encodeLeaseRunning*(msg: LeaseRunningMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeU64(msg.childProcessId)
  w.writeU64(msg.processGroupId)
  w.writeBool(msg.cleanupRegistered)
  # Absent rather than empty, so that without one the message is the one
  # every earlier daemon reads.
  if msg.witnessPath.len > 0:
    w.writeString(msg.witnessPath)
  w.data

proc decodeLeaseRunning*(payload: string; msg: var LeaseRunningMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  var childProcessId: uint64
  var processGroupId: uint64
  var cleanupRegistered: bool
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readU64(childProcessId): return false
  if not r.readU64(processGroupId): return false
  if not r.readBool(cleanupRegistered): return false
  var witnessPath = ""
  if r.remaining != 0:
    if not r.readString(witnessPath): return false
    if witnessPath.len == 0 or witnessPath.len > MaxWitnessPathLen:
      return false
  if r.remaining != 0: return false
  msg = LeaseRunningMessage(
    sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw),
    childProcessId: childProcessId,
    processGroupId: processGroupId,
    cleanupRegistered: cleanupRegistered,
    witnessPath: witnessPath
  )
  true

proc encodeLeaseRunningAck*(msg: LeaseRunningAckMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.data

proc decodeLeaseRunningAck*(payload: string;
    msg: var LeaseRunningAckMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if r.remaining != 0: return false
  msg = LeaseRunningAckMessage(sessionId: sessionId(sessionRaw),
      leaseId: leaseId(leaseRaw))
  true

# ---------------------------------------------------------------------------
# The finish, on the wire and back
# ---------------------------------------------------------------------------
#
# THREE INTEGERS, NOT A SUM TYPE. The codec has no variant encoding and
# adding one for a single message would need a second framing rule per
# arm; ``ExtensionCellWire`` already made the same trade for the same
# reason. So a finish travels as its kind plus the two integer columns the
# spine keeps, and the arms that carry no evidence write zeros into both.
#
# WHICH IS WHY THE DECODER IS A CONSTRUCTOR AND NOT A READER. Three
# independent integers off a socket can spell combinations that
# ``LeaseFinish`` has no room for -- that is what being outside the type
# system means -- so ``leaseFinishFromWire`` re-establishes by hand what
# the type establishes by construction everywhere else.

proc leaseFinishFromWire*(kindRaw, exitCode, signal: uint32;
                          finish: var LeaseFinish): string =
  ## Build a ``LeaseFinish`` from the three integers a frame carries, or
  ## say why those bytes are not one. ``finish`` is left untouched on
  ## refusal.
  ##
  ## THIS NO LONGER CATCHES A MESSAGE A CORRECT CLIENT COULD CONSTRUCT.
  ## It used to: ``finish`` took an outcome, an exit code, a signal and an
  ## ``hardLimitOrOom`` flag as four independently defaulted parameters,
  ## so "a kill beside exit status 0 and no signal" was one argument list
  ## away on the public API and the daemon had to be the party that
  ## refused it. ``LeaseFinish`` has no such argument list; every client
  ## in the world now reaches a constructor that will not build one.
  ##
  ## WHAT IT CATCHES IS A MALFORMED FRAME. Bytes on a socket come from
  ## whatever wrote them -- a peer speaking a different major version, a
  ## fuzzer, a corrupted buffer -- and none of those went through a
  ## constructor. Every clause below is therefore a statement about
  ## BYTES, and the honest name for bytes that spell no value of this type
  ## is "malformed", not "contradictory client".
  ##
  ## PURE, and separate from the daemon, as ``leaseObservationRefusal`` is:
  ## the states it refuses are ones no client library can be asked to
  ## produce, so the rule has to be assertable without one.
  if kindRaw > uint32(ord(high(LeaseFinishKind))):
    return "finish names no known outcome"
  let kind = LeaseFinishKind(int(kindRaw))
  case kind
  of lfSucceeded:
    if exitCode != 0'u32 or signal != 0'u32:
      return "a successful finish carries an exit status or a signal"
    finish = succeeded()
  of lfFailed:
    if signal != 0'u32:
      return "a failed finish carries a signal, which is a crash"
    if exitCode == 0'u32:
      return "a failed finish carries exit status 0"
    finish = failed(exitCode)
  of lfCrashed:
    if exitCode != 0'u32:
      return "a crashed finish carries an exit status"
    if signal == 0'u32:
      return "a crashed finish names no signal"
    finish = crashed(signal)
  of lfOomKilled, lfTimedOut, lfCapExceeded:
    if exitCode != 0'u32 and signal != 0'u32:
      return "a kill was reported by two kinds of evidence at once"
    var kill: KillEvidence
    if not killEvidence(exitCode, signal, kill):
      return "a kill was reported beside exit status 0 and no signal"
    finish =
      case kind
      of lfOomKilled: oomKilled(kill)
      of lfCapExceeded: capExceeded(kill)
      else: timedOut(kill)
  of lfCancelled, lfLaunchFailed:
    if exitCode != 0'u32 or signal != 0'u32:
      return "work that never produced a verdict carries one"
    finish = if kind == lfCancelled: cancelled() else: launchFailed()
  ""

const
  finishBlockTotals = 1'u32
  finishBlockProfile = 2'u32
  finishBlockWantExpected = 4'u32
    ## No fields: asks for the expected uncontended duration in the
    ## acknowledgement (`PressureMinor`).
  finishBlockMemoryProfile = 8'u32
    ## The tree's memory profile (`SizingMinor`).
  finishBlockIo = 16'u32
    ## The tree's read and written bytes (`SizingMinor`).
  finishBlockAfter = 32'u32
    ## The lease ids this execution declared it waited on (`SizingMinor`).
  finishBlockMemoryCap = 64'u32
    ## The launcher's memory-cap block (`MemoryCapMinor`).
  finishBlockIoProfile = 128'u32
    ## The tree's I/O series and block-I/O wait (`IoMinor`).
  finishBlockTask = 256'u32
    ## The task the execution ran, by id (`IdentityMinor`).
  finishBlockPartialTree = 512'u32
    ## No fields: the finish's figures cover only part of the tree
    ## (`PartialTreeMinor`).
  finishBlockMemoryFigures = 1024'u32
    ## The tree's memory figures (`MemoryFiguresMinor`).
  finishBlockKnownBits = finishBlockTotals or finishBlockProfile or
    finishBlockWantExpected or finishBlockMemoryProfile or finishBlockIo or
    finishBlockAfter or finishBlockMemoryCap or finishBlockIoProfile or
    finishBlockTask or finishBlockPartialTree or finishBlockMemoryFigures
  finishNeedKnownBit = 1'u8
  finishNeedCoversRunBit = 2'u8
  finishLeafPeakKnownBit = 4'u8
  finishLeafSwapPeakKnownBit = 8'u8
  finishMemoryFiguresKnownFlags = finishNeedKnownBit or
    finishNeedCoversRunBit or finishLeafPeakKnownBit or
    finishLeafSwapPeakKnownBit
    ## The memory figures' flags byte; unknown bits are refused.
  finishIoWaitKnownBit = 1'u8
    ## The I/O section's flags byte: the wait was measured.
  finishCapReachedBit = 1'u8
  finishExceededAdvisoryBit = 2'u8
  finishCapKnownFlags = finishCapReachedBit or finishExceededAdvisoryBit
    ## The memory-cap block's flags byte. Unknown bits are refused, as the
    ## presence bits are: a later flag arrives with a later minor, which a
    ## client sends only to a daemon that announced it.

proc writeFinishMemoryCap(w: var BinaryWriter; cap: FinishMemoryCap) =
  w.writeU64(cap.capBytes)
  w.writeU8(uint8(ord(cap.basis)))
  w.writeU64(cap.treePeakBytes)
  w.writeU8(uint8(ord(cap.peakSource)))
  var flags = 0'u8
  if cap.capReached: flags = flags or finishCapReachedBit
  if cap.exceededAdvisory: flags = flags or finishExceededAdvisoryBit
  w.writeU8(flags)

proc readFinishMemoryCap(r: var BinaryReader; cap: var FinishMemoryCap): bool =
  ## Structural: ordinals in range and no unknown flag. A block is present
  ## only when a launcher enforced or measured a cap, so its basis is never
  ## `none`: a launcher that applied no cap sends no block.
  var basisRaw, sourceRaw, flags: uint8
  var decoded = FinishMemoryCap(present: true)
  if not r.readU64(decoded.capBytes): return false
  if not r.readU8(basisRaw): return false
  if basisRaw == uint8(ord(mcbNone)) or
      basisRaw > uint8(ord(high(MemoryCapBasis))):
    return false
  decoded.basis = MemoryCapBasis(int(basisRaw))
  if not r.readU64(decoded.treePeakBytes): return false
  if not r.readU8(sourceRaw): return false
  if sourceRaw > uint8(ord(high(MemoryPeakSource))): return false
  decoded.peakSource = MemoryPeakSource(int(sourceRaw))
  if not r.readU8(flags): return false
  if (flags and not finishCapKnownFlags) != 0'u8: return false
  decoded.capReached = (flags and finishCapReachedBit) != 0'u8
  decoded.exceededAdvisory = (flags and finishExceededAdvisoryBit) != 0'u8
  cap = decoded
  true

proc writeFinishMemoryFigures(w: var BinaryWriter;
                              figures: FinishMemoryFigures) =
  var flags = 0'u8
  if figures.needKnown:
    flags = flags or finishNeedKnownBit
    if figures.needCoversRun: flags = flags or finishNeedCoversRunBit
  if figures.leafPeakKnown: flags = flags or finishLeafPeakKnownBit
  if figures.leafSwapPeakKnown: flags = flags or finishLeafSwapPeakKnownBit
  w.writeU8(flags)
  w.writeU64(if figures.needKnown: figures.needBytes else: 0'u64)
  w.writeU64(if figures.leafPeakKnown: figures.leafPeakBytes else: 0'u64)
  w.writeU64(if figures.leafSwapPeakKnown: figures.leafSwapPeakBytes
             else: 0'u64)

proc readFinishMemoryFigures(r: var BinaryReader;
                             figures: var FinishMemoryFigures): bool =
  ## A figure that was not measured is a cleared flag and a 0, never a
  ## number; and a block with no figure at all is one nobody sends.
  var flags: uint8
  var need, leafPeak, leafSwapPeak: uint64
  if not r.readU8(flags): return false
  if (flags and not finishMemoryFiguresKnownFlags) != 0'u8: return false
  if not r.readU64(need) or not r.readU64(leafPeak) or
      not r.readU64(leafSwapPeak): return false
  let needKnown = (flags and finishNeedKnownBit) != 0'u8
  let coversRun = (flags and finishNeedCoversRunBit) != 0'u8
  let leafPeakKnown = (flags and finishLeafPeakKnownBit) != 0'u8
  let leafSwapPeakKnown = (flags and finishLeafSwapPeakKnownBit) != 0'u8
  if not needKnown and not leafPeakKnown and not leafSwapPeakKnown:
    return false
  if coversRun and not needKnown: return false
  if not needKnown and need != 0'u64: return false
  if not leafPeakKnown and leafPeak != 0'u64: return false
  if not leafSwapPeakKnown and leafSwapPeak != 0'u64: return false
  figures = FinishMemoryFigures(needKnown: needKnown, needBytes: need,
    needCoversRun: coversRun, leafPeakKnown: leafPeakKnown,
    leafPeakBytes: leafPeak, leafSwapPeakKnown: leafSwapPeakKnown,
    leafSwapPeakBytes: leafSwapPeak)
  true

proc writeFinishTotalsBlock(w: var BinaryWriter; totals: FinishTotals;
                            profile: CpuProfile; wantExpected: bool;
                            sizing: FinishSizing; memoryCap: FinishMemoryCap;
                            taskId: string; partialTree: bool;
                            figures: FinishMemoryFigures) =
  ## The optional trailing block of `LeaseFinished` (`FinishTotalsMinor`):
  ## a u32 of presence bits, then the totals (bit 0) and the profile
  ## (bit 1). Written only when there is something in it, so a finish with
  ## neither is byte-identical to one from before the block existed -- and
  ## a client talking to an older daemon passes neither (see
  ## `runquota_client.finish`).
  var bits = 0'u32
  if totals.known: bits = bits or finishBlockTotals
  if profile.present: bits = bits or finishBlockProfile
  if wantExpected: bits = bits or finishBlockWantExpected
  if sizing.memoryProfile.present: bits = bits or finishBlockMemoryProfile
  if sizing.io.known: bits = bits or finishBlockIo
  # A longer list is not sent at all (see `MaxAfterLeases`).
  let sendsAfter = sizing.afterKnown and
    sizing.afterLeases.len <= MaxAfterLeases
  if sendsAfter: bits = bits or finishBlockAfter
  if memoryCap.present: bits = bits or finishBlockMemoryCap
  let sendsIo = sizing.ioProfile.present or sizing.ioProfile.waitKnown
  if sendsIo: bits = bits or finishBlockIoProfile
  # An id longer than any content address is not one, and is not sent.
  let sendsTask = taskId.len > 0 and taskId.len <= MaxIdentityIdBytes
  if sendsTask: bits = bits or finishBlockTask
  if partialTree: bits = bits or finishBlockPartialTree
  let sendsFigures = figures.needKnown or figures.leafPeakKnown or
    figures.leafSwapPeakKnown
  if sendsFigures: bits = bits or finishBlockMemoryFigures
  if bits == 0'u32:
    return
  w.writeU32(bits)
  if totals.known:
    w.writeU64(totals.cpuUserMicros)
    w.writeU64(totals.cpuSysMicros)
    w.writeU64(totals.maxRssBytes)
    w.writeU64(totals.majorPageFaults)
    w.writeU64(totals.durationMillis)
  if profile.present:
    let count = min(profile.samples.len, MaxCpuProfileSamples)
    w.writeU32(profile.intervalMillis)
    w.writeU16(uint16(count))
    for i in 0 ..< count:
      w.writeU16(profile.samples[i])
  # THE SIZING FIELDS FOLLOW, in bit order, so a reader that knows only the
  # bits below them still reads the frame position-correctly up to here.
  if sizing.memoryProfile.present:
    let count = min(sizing.memoryProfile.samplesMiB.len, MaxCpuProfileSamples)
    w.writeU32(sizing.memoryProfile.intervalMillis)
    w.writeU16(uint16(count))
    for i in 0 ..< count:
      w.writeU16(sizing.memoryProfile.samplesMiB[i])
  if sizing.io.known:
    w.writeU64(sizing.io.readBytes)
    w.writeU64(sizing.io.writeBytes)
  if sendsAfter:
    w.writeU16(uint16(sizing.afterLeases.len))
    for id in sizing.afterLeases:
      w.writeU64(id)
  # The memory-cap block last, in bit order like the sizing fields.
  if memoryCap.present:
    w.writeFinishMemoryCap(memoryCap)
  # THE I/O SECTION (`IoMinor`): the series (interval 0 and no samples when
  # only the wait was measured), then the flags byte and the wait.
  if sendsIo:
    let present = sizing.ioProfile.present
    let count =
      if present: min(sizing.ioProfile.samplesKiB.len, MaxCpuProfileSamples)
      else: 0
    w.writeU32(if present: sizing.ioProfile.intervalMillis else: 0'u32)
    w.writeU16(uint16(count))
    for i in 0 ..< count:
      w.writeU32(sizing.ioProfile.samplesKiB[i])
    w.writeU8(if sizing.ioProfile.waitKnown: finishIoWaitKnownBit else: 0'u8)
    w.writeU64(if sizing.ioProfile.waitKnown: sizing.ioProfile.waitMicros
               else: 0'u64)
  if sendsTask:
    w.writeString(taskId)
  if sendsFigures:
    w.writeFinishMemoryFigures(figures)

proc readFinishTotalsBlock(r: var BinaryReader; totals: var FinishTotals;
                           profile: var CpuProfile;
                           wantExpected: var bool;
                           sizing: var FinishSizing;
                           memoryCap: var FinishMemoryCap;
                           taskId: var string;
                           partialTree: var bool;
                           figures: var FinishMemoryFigures): bool =
  ## Reads the block `writeFinishTotalsBlock` wrote. Refuses unknown
  ## presence bits, a profile with a zero interval, and a profile longer
  ## than `MaxCpuProfileSamples`: a bound the sender is required to keep is
  ## a bound the receiver checks, or a peer could make the store hold an
  ## unbounded row.
  var bits: uint32
  if not r.readU32(bits): return false
  if bits == 0'u32 or (bits and not finishBlockKnownBits) != 0'u32:
    return false
  wantExpected = (bits and finishBlockWantExpected) != 0'u32
  partialTree = (bits and finishBlockPartialTree) != 0'u32
  if (bits and finishBlockTotals) != 0'u32:
    totals.known = true
    if not r.readU64(totals.cpuUserMicros): return false
    if not r.readU64(totals.cpuSysMicros): return false
    if not r.readU64(totals.maxRssBytes): return false
    if not r.readU64(totals.majorPageFaults): return false
    if not r.readU64(totals.durationMillis): return false
  if (bits and finishBlockProfile) != 0'u32:
    var interval: uint32
    var count: uint16
    if not r.readU32(interval): return false
    if not r.readU16(count): return false
    if interval == 0'u32 or count == 0'u16 or
        int(count) > MaxCpuProfileSamples:
      return false
    profile = CpuProfile(intervalMillis: interval, samples: @[])
    for i in 0 ..< int(count):
      var value: uint16
      if not r.readU16(value): return false
      profile.samples.add(value)
  if (bits and finishBlockMemoryProfile) != 0'u32:
    var interval: uint32
    var count: uint16
    if not r.readU32(interval): return false
    if not r.readU16(count): return false
    if interval == 0'u32 or count == 0'u16 or
        int(count) > MaxCpuProfileSamples:
      return false
    sizing.memoryProfile = MemoryProfile(intervalMillis: interval,
      samplesMiB: @[])
    for i in 0 ..< int(count):
      var value: uint16
      if not r.readU16(value): return false
      sizing.memoryProfile.samplesMiB.add(value)
  if (bits and finishBlockIo) != 0'u32:
    sizing.io.known = true
    if not r.readU64(sizing.io.readBytes): return false
    if not r.readU64(sizing.io.writeBytes): return false
  if (bits and finishBlockAfter) != 0'u32:
    var count: uint16
    if not r.readU16(count): return false
    if int(count) > MaxAfterLeases: return false
    sizing.afterKnown = true
    sizing.afterLeases = @[]
    for i in 0 ..< int(count):
      var id: uint64
      if not r.readU64(id): return false
      sizing.afterLeases.add(id)
  if (bits and finishBlockMemoryCap) != 0'u32:
    if not r.readFinishMemoryCap(memoryCap): return false
  if (bits and finishBlockIoProfile) != 0'u32:
    # Bounded like the CPU profile; an interval without samples, or
    # samples without an interval, is not a series anyone sent.
    var interval: uint32
    var count: uint16
    if not r.readU32(interval): return false
    if not r.readU16(count): return false
    if int(count) > MaxCpuProfileSamples or
        (interval == 0'u32) != (count == 0'u16):
      return false
    sizing.ioProfile = IoProfile(intervalMillis: interval, samplesKiB: @[])
    for i in 0 ..< int(count):
      var value: uint32
      if not r.readU32(value): return false
      sizing.ioProfile.samplesKiB.add(value)
    var flags: uint8
    var wait: uint64
    if not r.readU8(flags): return false
    if (flags and not finishIoWaitKnownBit) != 0'u8: return false
    if not r.readU64(wait): return false
    sizing.ioProfile.waitKnown = (flags and finishIoWaitKnownBit) != 0'u8
    sizing.ioProfile.waitMicros =
      if sizing.ioProfile.waitKnown: wait else: 0'u64
  if (bits and finishBlockTask) != 0'u32:
    # Bounded and non-empty: a present bit with no id names nothing.
    if not r.readString(taskId): return false
    if taskId.len == 0 or taskId.len > MaxIdentityIdBytes: return false
  if (bits and finishBlockMemoryFigures) != 0'u32:
    if not r.readFinishMemoryFigures(figures): return false
  true

type LeaseFinishedDecode* = enum
  ## What came of reading a ``LeaseFinished`` payload.
  ##
  ## THREE OUTCOMES RATHER THAN A BOOLEAN, because the daemon owes the
  ## middle one a COUNT. Honest completeness requires a loss to be counted rather than
  ## hidden, and "the peer sent bytes that spell no finish" is a loss of
  ## exactly one execution row -- indistinguishable, in a boolean, from a
  ## truncated frame that lost nothing anyone measured.
  lfdOk
  lfdMalformedPayload
    ## Truncated, over-long, or an unreadable field. Nothing was lost
    ## because nothing readable arrived.
  lfdContradictoryFinish
    ## Every field read, and the three that describe the finish spell no
    ## value of ``LeaseFinish``. ``msg`` then carries only the session and
    ## lease the frame named, so the receiver can charge the lost execution
    ## to that session's run; no finish is built.

proc encodeLeaseFinished*(msg: LeaseFinishedMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeU32(uint32(ord(msg.finish.kind)))
  w.writeU32(msg.finish.wireExitCode)
  w.writeU32(msg.finish.wireSignal)
  w.writeU64(msg.peakMemoryBytes)
  w.writeU32(msg.processCount)
  w.writeU64(msg.majorPageFaults)
  w.writeU32(msg.pressureEvents)
  w.writeDiagnostic(msg.diagnostic)
  w.writeFinishTotalsBlock(msg.totals, msg.cpuProfile,
    msg.wantExpectedDuration, msg.sizing, msg.memoryCap, msg.taskId,
    msg.partialTree, msg.memoryFigures)
  w.data

proc decodeLeaseFinished*(payload: string;
    msg: var LeaseFinishedMessage): LeaseFinishedDecode =
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  var kindRaw: uint32
  var exitCode: uint32
  var signal: uint32
  var peakMemoryBytes: uint64
  var processCount: uint32
  var majorPageFaults: uint64
  var pressureEvents: uint32
  var diagnostic: Diagnostic
  if not r.readU64(sessionRaw): return lfdMalformedPayload
  if not r.readU64(leaseRaw): return lfdMalformedPayload
  if not r.readU32(kindRaw): return lfdMalformedPayload
  if not r.readU32(exitCode): return lfdMalformedPayload
  if not r.readU32(signal): return lfdMalformedPayload
  if not r.readU64(peakMemoryBytes): return lfdMalformedPayload
  if not r.readU32(processCount): return lfdMalformedPayload
  if not r.readU64(majorPageFaults): return lfdMalformedPayload
  if not r.readU32(pressureEvents): return lfdMalformedPayload
  if not r.readDiagnostic(diagnostic): return lfdMalformedPayload
  # THE TOTALS BLOCK IS OPTIONAL (`FinishTotalsMinor`): an older client
  # sends none, and its finish decodes with the totals not known.
  var totals = FinishTotals(known: false)
  var profile = noCpuProfile()
  var wantExpected = false
  var sizing = noFinishSizing()
  var memoryCap = FinishMemoryCap(present: false)
  var taskId = ""
  var partialTree = false
  var figures = FinishMemoryFigures()
  if r.remaining != 0:
    if not r.readFinishTotalsBlock(totals, profile, wantExpected, sizing,
        memoryCap, taskId, partialTree, figures):
      return lfdMalformedPayload
  if r.remaining != 0: return lfdMalformedPayload
  var finish: LeaseFinish
  if leaseFinishFromWire(kindRaw, exitCode, signal, finish).len > 0:
    msg = LeaseFinishedMessage(sessionId: sessionId(sessionRaw),
      leaseId: leaseId(leaseRaw))
    return lfdContradictoryFinish
  # A CAP KILL NAMES A CAP. `lfCapExceeded` says the tree was killed by the
  # cap its grant carried, and the block is where that cap and the peak
  # that passed it are; without it the finish claims a breach of nothing,
  # which is the same kind of unsupported conclusion the kill evidence rule
  # refuses.
  if finish.kind == lfCapExceeded and not memoryCap.present:
    msg = LeaseFinishedMessage(sessionId: sessionId(sessionRaw),
      leaseId: leaseId(leaseRaw))
    return lfdContradictoryFinish
  msg = LeaseFinishedMessage(
    sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw),
    finish: finish,
    peakMemoryBytes: peakMemoryBytes,
    processCount: processCount,
    majorPageFaults: majorPageFaults,
    pressureEvents: pressureEvents,
    diagnostic: diagnostic,
    totals: totals,
    cpuProfile: profile,
    sizing: sizing,
    wantExpectedDuration: wantExpected,
    memoryCap: memoryCap,
    taskId: taskId,
    partialTree: partialTree,
    memoryFigures: figures
  )
  lfdOk

proc encodeLeaseFinishedAck*(msg: LeaseFinishedAckMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  # The expected duration trails only when the finish asked for it, so an
  # ack to a client that did not is byte-identical to minor 6's.
  if msg.expectedKnown:
    w.writeU64(msg.expectedUncontendedMillis)
  w.data

proc decodeLeaseFinishedAck*(payload: string;
    msg: var LeaseFinishedAckMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  var expectedKnown = false
  var expected = 0'u64
  if r.remaining != 0:
    if not r.readU64(expected): return false
    expectedKnown = true
  if r.remaining != 0: return false
  msg = LeaseFinishedAckMessage(sessionId: sessionId(sessionRaw),
      leaseId: leaseId(leaseRaw), expectedKnown: expectedKnown,
      expectedUncontendedMillis: expected)
  true

proc encodeStatus*(msg: DaemonStatusMessage): string =
  var w = writer()
  w.writeU32(msg.activeSessions)
  w.writeU32(msg.activeLeases)
  w.writeU32(msg.queuedLeases)
  w.writeU32(msg.supervisorLostLeases)
  w.writeU32(msg.finishedLeases)
  w.writeU64(msg.totalGranted)
  w.writeU64(msg.totalFinished)
  w.data

proc decodeStatus*(payload: string; msg: var DaemonStatusMessage): bool =
  var r = reader(payload)
  var activeSessions: uint32
  var activeLeases: uint32
  var queuedLeases: uint32
  var supervisorLostLeases: uint32
  var finishedLeases: uint32
  var totalGranted: uint64
  var totalFinished: uint64
  if not r.readU32(activeSessions): return false
  if not r.readU32(activeLeases): return false
  if not r.readU32(queuedLeases): return false
  if not r.readU32(supervisorLostLeases): return false
  if not r.readU32(finishedLeases): return false
  if not r.readU64(totalGranted): return false
  if not r.readU64(totalFinished): return false
  if r.remaining != 0: return false
  msg = DaemonStatusMessage(
    activeSessions: activeSessions,
    activeLeases: activeLeases,
    queuedLeases: queuedLeases,
    supervisorLostLeases: supervisorLostLeases,
    finishedLeases: finishedLeases,
    totalGranted: totalGranted,
    totalFinished: totalFinished
  )
  true

proc encodeProtocolError*(msg: ProtocolErrorMessage): string =
  var w = writer()
  w.writeDiagnostic(msg.diagnostic)
  w.data

proc decodeProtocolError*(payload: string;
    msg: var ProtocolErrorMessage): bool =
  var r = reader(payload)
  var diagnostic: Diagnostic
  if not r.readDiagnostic(diagnostic): return false
  if r.remaining != 0: return false
  msg = ProtocolErrorMessage(diagnostic: diagnostic)
  true

const
  ObservationFutureSkewMillis* = 2_000'i64
    ## How far ahead of the daemon's clock a client's reading may be
    ## stamped before it is refused. Not zero: the client and the daemon
    ## read two different clocks, and a few hundred milliseconds of skew
    ## between two calls to the same wall clock is ordinary. Two seconds of
    ## slack, and a figure stamped beyond it is refused — a measurement
    ## from the future was not made.
  ObservationMaxAgeMillis* = 30_000'i64
    ## How old a reading may be and still be folded into ``self_*``.
    ##
    ## THIS BOUND IS THE ONE THAT PROTECTS THE ARITHMETIC. ``foreign =
    ## host_total - sum(self)`` subtracts two measurements and means
    ## nothing unless both describe about the same instant; the ambient load sampler found this
    ## the expensive way, where self figures read a moment after the host
    ## counters produced rows describing no moment that ever existed. A
    ## half-minute-old figure summed into a sample taken now is the same
    ## defect with a bigger gap, so it is refused rather than folded in.

proc leaseObservationRefusal*(msg: LeaseObservationMessage;
                              nowUnixMillis: int64): string =
  ## Why this observation must be rejected, or "" if it is acceptable.
  ##
  ## PURE, and separate from the daemon, so the refusal can be exercised
  ## on values a well-behaved client cannot send. The daemon adds the
  ## checks only it can make — that the session exists and that the lease
  ## belongs to it — because those need daemon state.
  ##
  ## A REFUSAL IS TOTAL. There is no such thing as accepting the memory
  ## figure from a report whose timestamp is a lie: the caller applies
  ## nothing until this has returned "".
  if msg.sampledAtUnixMillis == 0'u64:
    return "observation carries no sample time"
  let sampledAt = int64(msg.sampledAtUnixMillis)
  if sampledAt < 0:
    return "observation sample time is not representable"
  if sampledAt - nowUnixMillis > ObservationFutureSkewMillis:
    return "observation sample time is " & $(sampledAt - nowUnixMillis) &
      "ms in the future"
  if nowUnixMillis - sampledAt > ObservationMaxAgeMillis:
    return "observation sample time is " & $(nowUnixMillis - sampledAt) &
      "ms stale"
  ""

proc encodeLeaseObservation*(msg: LeaseObservationMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeU32(msg.cpuMilliPct)
  w.writeU64(msg.rssBytes)
  w.writeU64(msg.sampledAtUnixMillis)
  w.data

proc decodeLeaseObservation*(payload: string;
    msg: var LeaseObservationMessage): bool =
  ## ALL OR NOTHING. ``msg`` is assigned once, at the end, from locals: a
  ## payload that runs out halfway through leaves the caller's message
  ## exactly as it was, so there is no state in which half a report has
  ## been applied. The trailing-bytes check is part of the same rule — a
  ## frame carrying more than this message is not this message.
  var r = reader(payload)
  var sessionRaw: uint64
  var leaseRaw: uint64
  var cpuMilliPct: uint32
  var rssBytes: uint64
  var sampledAtUnixMillis: uint64
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readU32(cpuMilliPct): return false
  if not r.readU64(rssBytes): return false
  if not r.readU64(sampledAtUnixMillis): return false
  if r.remaining != 0: return false
  msg = LeaseObservationMessage(
    sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw),
    cpuMilliPct: cpuMilliPct,
    rssBytes: rssBytes,
    sampledAtUnixMillis: sampledAtUnixMillis
  )
  true

proc observedCpuPct*(cpuMilliPct: uint32): float64 =
  ## The wire's integer thousandths-of-a-percent as the percent
  ## ``ambient.nim`` sums.
  float64(cpuMilliPct) / 1000.0

# ---------------------------------------------------------------------------
# The standalone flush: observations buffered with no daemon present,
# delivered once at exit if a daemon happens to be there by then.
# ---------------------------------------------------------------------------

const MaxDeferredRecords* = 4096'u32
  ## A bound on the wire, not merely on the buffer. The frame limit already
  ## caps the payload, but a length prefix a peer can set to four billion is
  ## an allocation a peer can ask for before a single record has been read;
  ## the decoder refuses past this before reserving anything.

proc encodeDeferredObservations*(msg: DeferredObservationsMessage): string =
  var w = writer()
  w.writeString(msg.tool)
  w.writeString(msg.toolVersion)
  w.writeString(msg.invocationKind)
  w.writeU32(uint32(ord(msg.completeness)))
  w.writeU32(msg.droppedObservations)
  w.writeU32(uint32(msg.records.len))
  for record in msg.records:
    w.writeString(record.label)
    w.writeBytes(record.commandStatsId)
    w.writeU64(record.startedAtUnixMillis)
    w.writeU64(record.finishedAtUnixMillis)
    w.writeU32(uint32(ord(record.finish.kind)))
    w.writeU32(record.finish.wireExitCode)
    w.writeU32(record.finish.wireSignal)
    w.writeU64(record.peakRssBytes)
    w.writeU32(record.processCount)
    w.writeU64(record.majorPageFaults)
  w.data

proc decodeDeferredObservations*(payload: string;
    msg: var DeferredObservationsMessage; contradictory: var int): bool =
  ## ALL OR NOTHING, like every other decoder here: ``msg`` is assigned once
  ## at the end from locals, so a payload that runs out in the middle of the
  ## seventh record leaves the caller's message untouched rather than
  ## holding six records and a claim about how many there were.
  ##
  ## EXCEPT FOR A RECORD WHOSE THREE FINISH INTEGERS SPELL NO
  ## ``LeaseFinish``, WHICH IS DROPPED AND COUNTED IN ``contradictory``
  ## RATHER THAN FAILING THE BATCH. Per record, not per batch, and that is
  ## the difference between the smallest honest degradation and the
  ## largest: a batch is one client's entire exit flush, and throwing a
  ## hundred readable rows away because the hundred-and-first is malformed
  ## is a bigger loss than the one the refusal exists to prevent. The
  ## count is an out-parameter rather than a field of the message because
  ## it is a fact about the BYTES, not about the flush the client made,
  ## and the message is what the client said.
  contradictory = 0
  var r = reader(payload)
  var tool: string
  var toolVersion: string
  var invocationKind: string
  var completenessRaw: uint32
  var droppedObservations: uint32
  var count: uint32
  if not r.readString(tool): return false
  if not r.readString(toolVersion): return false
  if not r.readString(invocationKind): return false
  if not r.readU32(completenessRaw): return false
  if completenessRaw > uint32(ord(high(CaptureCompleteness))): return false
  if not r.readU32(droppedObservations): return false
  if not r.readU32(count): return false
  if count > MaxDeferredRecords: return false
  var records: seq[DeferredExecutionRecord] = @[]
  for _ in 0 ..< int(count):
    var record: DeferredExecutionRecord
    var kindRaw, exitCode, signal: uint32
    if not r.readString(record.label): return false
    if not r.readBytes(record.commandStatsId): return false
    # Repaired as a lease request's is, so the record groups with it; not
    # cut, as it never was.
    record.commandStatsId = repairedUtf8(record.commandStatsId)
    if not r.readU64(record.startedAtUnixMillis): return false
    if not r.readU64(record.finishedAtUnixMillis): return false
    if not r.readU32(kindRaw): return false
    if not r.readU32(exitCode): return false
    if not r.readU32(signal): return false
    if not r.readU64(record.peakRssBytes): return false
    if not r.readU32(record.processCount): return false
    if not r.readU64(record.majorPageFaults): return false
    # READ WHOLE, THEN JUDGED. The record's remaining fields have to be
    # consumed either way or the reader loses its place in the batch and
    # every record after this one becomes garbage.
    if leaseFinishFromWire(kindRaw, exitCode, signal, record.finish).len > 0:
      contradictory += 1
      continue
    records.add(record)
  if r.remaining != 0: return false
  msg = DeferredObservationsMessage(
    tool: tool,
    toolVersion: toolVersion,
    invocationKind: invocationKind,
    completeness: CaptureCompleteness(int(completenessRaw)),
    droppedObservations: droppedObservations,
    records: records
  )
  true

proc deferredObservationsRefusal*(msg: DeferredObservationsMessage;
                                  contradictoryRecords = 0): string =
  ## Why a decoded flush is not recordable, or "" when it is.
  ##
  ## THE REFUSAL THIS MILESTONE TURNS ON. A standalone client's window was
  ## never drained by anything, so it is incomplete by construction; a batch
  ## claiming ``ccComplete`` would put a window that lost an unknown number
  ## of observations into the store as an authoritative one, which is the
  ## single thing honest completeness forbids by name. Refused here — in a pure predicate
  ## on the message — rather than inside the daemon's handler, so it can be
  ## asserted at the exact value that straddles the boundary.
  if msg.completeness == ccComplete:
    return "a deferred batch may not claim a complete capture window"
  if msg.tool.len == 0:
    return "a deferred batch must say which tool produced it"
  # ``contradictoryRecords`` IS WHAT THE DECODER THREW AWAY, and it is a
  # parameter rather than a field of the message because it is a fact
  # about the BYTES and the message is what the client said. Without it a
  # flush whose every record was malformed would be refused below as
  # "nothing in it", and the one number saying a loss happened would go
  # with it -- honest completeness wants that number at the run's granularity, which
  # means the ``runs`` row still has to be written for it to sit in.
  if msg.records.len == 0 and msg.droppedObservations == 0 and
      contradictoryRecords == 0:
    return "a deferred batch with nothing in it and nothing dropped"
  ""

# ---------------------------------------------------------------------------
# The extension WRITE path: declaration, then rows.
# ---------------------------------------------------------------------------

const
  MaxExtensionMigrations* = 64
  MaxExtensionColumns* = 128
    ## Bounds on the two variable-length parts, so a malformed length
    ## prefix allocates a bounded amount rather than whatever a 32-bit
    ## count says. The store refuses anything it cannot name anyway; these
    ## exist so the DECODER never has to trust the number to find out.

proc wireNull*(): ExtensionCellWire =
  ExtensionCellWire(kind: extCellNull)

proc wireText*(value: string): ExtensionCellWire =
  ExtensionCellWire(kind: extCellText, text: value)

proc wireInt*(value: int64): ExtensionCellWire =
  ExtensionCellWire(kind: extCellInt, number: value)

proc wireReal*(value: float64): ExtensionCellWire =
  ExtensionCellWire(kind: extCellReal, realBits: cast[uint64](value))

proc wireRealValue*(cell: ExtensionCellWire): float64 =
  cast[float64](cell.realBits)

proc writeCell(w: var BinaryWriter; cell: ExtensionCellWire) =
  w.writeU8(uint8(ord(cell.kind)))
  w.writeString(cell.text)
  w.writeU64(cast[uint64](cell.number))
  w.writeU64(cell.realBits)

proc readCell(r: var BinaryReader; cell: var ExtensionCellWire): bool =
  var kindRaw: uint8
  var text: string
  var number, realBits: uint64
  if not r.readU8(kindRaw): return false
  if kindRaw > uint8(ord(high(ExtensionCellKind))): return false
  if not r.readString(text): return false
  if not r.readU64(number): return false
  if not r.readU64(realBits): return false
  cell = ExtensionCellWire(kind: ExtensionCellKind(kindRaw), text: text,
    number: cast[int64](number), realBits: realBits)
  true

proc encodeDeclareExtension*(msg: DeclareExtensionMessage): string =
  ## The SQL-text form when ``msg.declarative`` is false (a client below
  ## `ExtensionSchemaMinor`), else the data form: after the session,
  ## the extension id, the owner and the version, a u32 count of steps;
  ## per step a u32 count of operations; per operation a u8 kind (1 create
  ## the table, 2 add a column, 3 create an index, 4 release a column, 5
  ## create a run-keyed table) and its payload.
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeString(msg.extensionId)
  w.writeString(msg.owner)
  w.writeU32(msg.schemaVersion)
  if not msg.declarative:
    w.writeU32(uint32(msg.migrations.len))
    for step in msg.migrations:
      w.writeString(step)
    return w.data
  # The ladder's one byte form, shared with the store's registry.
  w.data.add(encodeLadder(msg.steps))
  w.data

proc decodeDeclareExtension*(payload: string;
                             msg: var DeclareExtensionMessage;
                             declarative = false;
                             releases = false;
                             runTables = false): bool =
  ## ``declarative`` is whether the sender announced
  ## `ExtensionSchemaMinor` or above, which is what decides the form;
  ## ``releases`` whether it announced `LadderReleaseMinor` or above, which
  ## decides whether operation kind 4 (release a column) is defined;
  ## ``runTables`` whether it announced `RunExtensionMinor` or above, which
  ## decides whether kind 5 (create a run-keyed table) is.
  var r = reader(payload)
  var sessionRaw: uint64
  var extensionId, owner: string
  var schemaVersion, stepCount: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readString(extensionId): return false
  if not r.readString(owner): return false
  if not r.readU32(schemaVersion): return false
  var migrations: seq[string] = @[]
  var steps: seq[LadderStep] = @[]
  if not declarative:
    if not r.readU32(stepCount): return false
    if stepCount > uint32(MaxExtensionMigrations): return false
    for _ in 0 ..< stepCount:
      var step: string
      if not r.readString(step): return false
      migrations.add(step)
  else:
    # The ladder's one byte form (``runquota_ladder.decodeLadder``), which
    # bounds every count and refuses an operation kind or a flag bit this
    # minor does not define.
    var pos = r.pos
    if not decodeLadder(payload, pos, steps, releases, runTables):
      return false
    r.pos = pos
  if declarative and r.remaining != 0: return false
  msg = DeclareExtensionMessage(
    sessionId: sessionId(sessionRaw),
    extensionId: extensionId,
    owner: owner,
    schemaVersion: schemaVersion,
    migrations: migrations,
    declarative: declarative,
    steps: steps)
  true

proc encodeExtensionDeclared*(msg: ExtensionDeclaredMessage): string =
  var w = writer()
  w.writeBool(msg.accepted)
  w.writeString(msg.outcome)
  w.data

proc decodeExtensionDeclared*(payload: string;
                              msg: var ExtensionDeclaredMessage): bool =
  var r = reader(payload)
  var accepted: bool
  var outcome: string
  if not r.readBool(accepted): return false
  if not r.readString(outcome): return false
  msg = ExtensionDeclaredMessage(accepted: accepted, outcome: outcome)
  true

proc encodeExtensionRow*(msg: ExtensionRowMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeString(msg.extensionId)
  w.writeU32(msg.schemaVersion)
  w.writeU32(uint32(msg.columns.len))
  for name in msg.columns:
    w.writeString(name)
  w.writeU32(uint32(msg.values.len))
  for cell in msg.values:
    w.writeU8(uint8(ord(cell.kind)))
    w.writeString(cell.text)
    w.writeU64(cast[uint64](cell.number))
    w.writeU64(cell.realBits)
  w.data

proc decodeExtensionRow*(payload: string; msg: var ExtensionRowMessage): bool =
  var r = reader(payload)
  var sessionRaw, leaseRaw: uint64
  var extensionId: string
  var schemaVersion, columnCount, valueCount: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readString(extensionId): return false
  if not r.readU32(schemaVersion): return false
  if not r.readU32(columnCount): return false
  if columnCount > uint32(MaxExtensionColumns): return false
  var columns: seq[string] = @[]
  for _ in 0 ..< columnCount:
    var name: string
    if not r.readString(name): return false
    columns.add(name)
  if not r.readU32(valueCount): return false
  if valueCount > uint32(MaxExtensionColumns): return false
  var values: seq[ExtensionCellWire] = @[]
  for _ in 0 ..< valueCount:
    var kindRaw: uint8
    var text: string
    var number, realBits: uint64
    if not r.readU8(kindRaw): return false
    # A STORAGE CLASS THE DAEMON DOES NOT KNOW IS REFUSED, NOT DEFAULTED.
    # Defaulting an unknown class to text would write the wrong literal
    # into a column whose type the client, not RunQuota, chose.
    if kindRaw > uint8(ord(high(ExtensionCellKind))): return false
    if not r.readString(text): return false
    if not r.readU64(number): return false
    if not r.readU64(realBits): return false
    values.add(ExtensionCellWire(
      kind: ExtensionCellKind(kindRaw),
      text: text,
      number: cast[int64](number),
      realBits: realBits))
  msg = ExtensionRowMessage(
    sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw),
    extensionId: extensionId,
    schemaVersion: schemaVersion,
    columns: columns,
    values: values)
  true

proc encodeRunExtensionRow*(msg: RunExtensionRowMessage): string =
  ## `ExtensionRow`'s form, with the row's index within the run (a u64,
  ## at most 2^32 - 1) in the place of the lease.
  encodeExtensionRow(ExtensionRowMessage(sessionId: msg.sessionId,
    leaseId: leaseId(uint64(msg.rowIndex)), extensionId: msg.extensionId,
    schemaVersion: msg.schemaVersion, columns: msg.columns,
    values: msg.values))

proc decodeRunExtensionRow*(payload: string;
                            msg: var RunExtensionRowMessage): bool =
  var row: ExtensionRowMessage
  if not decodeExtensionRow(payload, row): return false
  if row.leaseId.value > uint64(high(uint32)): return false
  msg = RunExtensionRowMessage(sessionId: row.sessionId,
    rowIndex: uint32(row.leaseId.value), extensionId: row.extensionId,
    schemaVersion: row.schemaVersion, columns: row.columns,
    values: row.values)
  true

proc extensionRowRefusal*(msg: ExtensionRowMessage): string =
  ## Why this row must be rejected before the store is ever consulted,
  ## or "" if it is worth passing on.
  ##
  ## A COUNT MISMATCH IS THE ONE THE TRANSPORT MUST CATCH. The store
  ## indexes ``values`` by the position of ``columns``, so a row with
  ## fewer values than columns is not a refusal there but an out-of-bounds
  ## read — and a row with MORE values silently drops the extras into a
  ## table the client believes it filled.
  if msg.extensionId.len == 0:
    return "an extension row must name its extension"
  if msg.columns.len == 0:
    return "an extension row with no columns"
  if msg.columns.len != msg.values.len:
    return "an extension row with " & $msg.columns.len & " columns and " &
      $msg.values.len & " values"
  if msg.schemaVersion == 0:
    return "an extension row declaring schema version 0"
  ""

# ---------------------------------------------------------------------------
# The read path: stats queries over the socket.
# ---------------------------------------------------------------------------

proc writeProfileIdentity(w: var BinaryWriter; profile: ProfileIdentityWire) =
  ## THE HARDWARE DIMENSION TRAVELS WITH EVERY ANSWER. It is written by one
  ## helper used by all three result shapes so that a result shape added
  ## later cannot quietly omit it.
  w.writeString(profile.hostId)
  w.writeBool(profile.profileIdPresent)
  w.writeString(profile.profileId)
  w.writeString(profile.profileHash)
  w.writeString(profile.cpuModel)
  w.writeU64(profile.logicalCores)

proc readProfileIdentity(r: var BinaryReader;
    profile: var ProfileIdentityWire): bool =
  var hostId, profileId, profileHash, cpuModel: string
  var present: bool
  var logicalCores: uint64
  if not r.readString(hostId): return false
  if not r.readBool(present): return false
  if not r.readString(profileId): return false
  if not r.readString(profileHash): return false
  if not r.readString(cpuModel): return false
  if not r.readU64(logicalCores): return false
  profile = ProfileIdentityWire(hostId: hostId, profileIdPresent: present,
    profileId: profileId, profileHash: profileHash, cpuModel: cpuModel,
    logicalCores: logicalCores)
  true

proc encodeStatsQuery*(msg: StatsQueryMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU32(uint32(ord(msg.subject)))
  w.writeBytes(msg.statsKey)
  w.writeU32(uint32(ord(msg.scope)))
  w.writeU32(uint32(ord(msg.span)))
  w.writeU32(msg.limit)
  w.writeString(msg.extensionId)
  w.writeU32(uint32(msg.extensionColumns.len))
  for name in msg.extensionColumns:
    w.writeString(name)
  w.data

proc decodeStatsQuery*(payload: string; msg: var StatsQueryMessage): bool =
  var r = reader(payload)
  var sessionRaw: uint64
  var subjectRaw, scopeRaw, spanRaw, limit: uint32
  var statsKey: string
  if not r.readU64(sessionRaw): return false
  if not r.readU32(subjectRaw): return false
  if subjectRaw > uint32(ord(high(StatsSubject))): return false
  if not r.readBytes(statsKey): return false
  # The key names what a lease request's id became (`wireStatsId`).
  statsKey = wireStatsId(statsKey)
  if not r.readU32(scopeRaw): return false
  # A SCOPE THE DAEMON DOES NOT KNOW IS REFUSED, NOT DEFAULTED. Defaulting
  # an unrecognised widening request to the narrow value would be safe;
  # defaulting it to the wide one would over-share, and a decoder that
  # silently picks either makes the caller's request unknowable.
  if scopeRaw > uint32(ord(high(StatsScopeWire))): return false
  if not r.readU32(spanRaw): return false
  if spanRaw > uint32(ord(high(ProfileSpanWire))): return false
  if not r.readU32(limit): return false
  var extensionId: string
  var columnCount: uint32
  if not r.readString(extensionId): return false
  if not r.readU32(columnCount): return false
  var extensionColumns: seq[string] = @[]
  for _ in 0 ..< columnCount:
    var name: string
    if not r.readString(name): return false
    extensionColumns.add(name)
  if r.remaining != 0: return false
  msg = StatsQueryMessage(
    sessionId: sessionId(sessionRaw),
    subject: StatsSubject(int(subjectRaw)),
    statsKey: statsKey,
    scope: StatsScopeWire(int(scopeRaw)),
    span: ProfileSpanWire(int(spanRaw)),
    limit: limit,
    extensionId: extensionId,
    extensionColumns: extensionColumns
  )
  true

proc encodeStatsResponse*(msg: StatsResponseMessage): string =
  var w = writer()
  w.writeU32(uint32(ord(msg.subject)))
  w.writeBytes(msg.statsKey)
  w.writeU32(uint32(ord(msg.knowledge)))
  w.writeU32(uint32(ord(msg.scopeApplied)))
  w.writeU32(uint32(ord(msg.spanApplied)))
  w.writeBool(msg.ownerUidPresent)
  w.writeU64(msg.ownerUid)
  w.writeBool(msg.captureEnabled)
  w.writeU32(uint32(msg.distributions.len))
  for entry in msg.distributions:
    w.writeProfileIdentity(entry.profile)
    w.writeU32(uint32(ord(entry.knowledge)))
    w.writeU64(entry.sampleCount)
    w.writeU64(entry.durationMillisMin)
    w.writeU64(entry.durationMillisP50)
    w.writeU64(entry.durationMillisP90)
    w.writeU64(entry.durationMillisMax)
    w.writeU64(entry.peakRssBytesMax)
  w.writeU32(uint32(msg.executions.len))
  for entry in msg.executions:
    w.writeString(entry.executionId)
    w.writeBytes(entry.statsKey)
    w.writeProfileIdentity(entry.profile)
    w.writeBool(entry.ownerUidPresent)
    w.writeU64(entry.ownerUid)
    w.writeU64(entry.startedAtUnixMillis)
    w.writeU64(entry.durationMillis)
    w.writeU64(entry.peakRssBytes)
    w.writeU64(entry.exitStatus)
    w.writeString(entry.termination)
  w.writeU32(uint32(msg.rankings.len))
  for entry in msg.rankings:
    w.writeBytes(entry.statsKey)
    w.writeProfileIdentity(entry.profile)
    w.writeU64(entry.sampleCount)
    w.writeU64(entry.totalDurationMillis)
    w.writeU64(entry.maxDurationMillis)
  w.writeU32(uint32(msg.extensionRows.len))
  for entry in msg.extensionRows:
    w.writeString(entry.hostId)
    w.writeString(entry.executionId)
    w.writeBytes(entry.statsKey)
    w.writeProfileIdentity(entry.profile)
    w.writeBool(entry.ownerUidPresent)
    w.writeU64(entry.ownerUid)
    w.writeU32(uint32(entry.columns.len))
    for name in entry.columns:
      w.writeString(name)
    w.writeU32(uint32(entry.values.len))
    for value in entry.values:
      w.writeString(value)
  w.writeDiagnostic(msg.diagnostic)
  # THE NEEDS LAST, from `MemoryFiguresMinor`: a number of runs and the
  # largest need for each distribution, in their order. Left out when no
  # distribution has one, so such an answer has the bytes it always had. An
  # older client refuses the extra bytes: the daemon clears the figures for
  # one before it encodes.
  var withNeeds = false
  for entry in msg.distributions:
    if entry.needRuns > 0: withNeeds = true
  if withNeeds:
    for entry in msg.distributions:
      w.writeU64(entry.needRuns)
      w.writeU64(if entry.needRuns > 0: entry.needBytesMax else: 0'u64)
  w.data

proc decodeStatsResponse*(payload: string;
    msg: var StatsResponseMessage): bool =
  var r = reader(payload)
  var subjectRaw, knowledgeRaw, scopeRaw, spanRaw, count: uint32
  var statsKey: string
  var ownerUidPresent, captureEnabled: bool
  var ownerUid: uint64
  if not r.readU32(subjectRaw): return false
  if subjectRaw > uint32(ord(high(StatsSubject))): return false
  if not r.readBytes(statsKey): return false
  if not r.readU32(knowledgeRaw): return false
  if knowledgeRaw > uint32(ord(high(StatsKnowledgeWire))): return false
  if not r.readU32(scopeRaw): return false
  if scopeRaw > uint32(ord(high(StatsScopeWire))): return false
  if not r.readU32(spanRaw): return false
  if spanRaw > uint32(ord(high(ProfileSpanWire))): return false
  if not r.readBool(ownerUidPresent): return false
  if not r.readU64(ownerUid): return false
  if not r.readBool(captureEnabled): return false

  var distributions: seq[ResourceDistributionWire] = @[]
  if not r.readU32(count): return false
  for _ in 0 ..< count:
    var entry: ResourceDistributionWire
    var entryKnowledge: uint32
    if not r.readProfileIdentity(entry.profile): return false
    if not r.readU32(entryKnowledge): return false
    if entryKnowledge > uint32(ord(high(StatsKnowledgeWire))): return false
    entry.knowledge = StatsKnowledgeWire(int(entryKnowledge))
    if not r.readU64(entry.sampleCount): return false
    if not r.readU64(entry.durationMillisMin): return false
    if not r.readU64(entry.durationMillisP50): return false
    if not r.readU64(entry.durationMillisP90): return false
    if not r.readU64(entry.durationMillisMax): return false
    if not r.readU64(entry.peakRssBytesMax): return false
    distributions.add(entry)

  var executions: seq[ExecutionSummaryWire] = @[]
  if not r.readU32(count): return false
  for _ in 0 ..< count:
    var entry: ExecutionSummaryWire
    if not r.readString(entry.executionId): return false
    if not r.readBytes(entry.statsKey): return false
    if not r.readProfileIdentity(entry.profile): return false
    if not r.readBool(entry.ownerUidPresent): return false
    if not r.readU64(entry.ownerUid): return false
    if not r.readU64(entry.startedAtUnixMillis): return false
    if not r.readU64(entry.durationMillis): return false
    if not r.readU64(entry.peakRssBytes): return false
    if not r.readU64(entry.exitStatus): return false
    if not r.readString(entry.termination): return false
    executions.add(entry)

  var rankings: seq[KeyRankingWire] = @[]
  if not r.readU32(count): return false
  for _ in 0 ..< count:
    var entry: KeyRankingWire
    if not r.readBytes(entry.statsKey): return false
    if not r.readProfileIdentity(entry.profile): return false
    if not r.readU64(entry.sampleCount): return false
    if not r.readU64(entry.totalDurationMillis): return false
    if not r.readU64(entry.maxDurationMillis): return false
    rankings.add(entry)

  var extensionRows: seq[ExtensionRowWire] = @[]
  if not r.readU32(count): return false
  for _ in 0 ..< count:
    var entry: ExtensionRowWire
    var inner: uint32
    if not r.readString(entry.hostId): return false
    if not r.readString(entry.executionId): return false
    if not r.readBytes(entry.statsKey): return false
    if not r.readProfileIdentity(entry.profile): return false
    if not r.readBool(entry.ownerUidPresent): return false
    if not r.readU64(entry.ownerUid): return false
    if not r.readU32(inner): return false
    for _ in 0 ..< inner:
      var name: string
      if not r.readString(name): return false
      entry.columns.add(name)
    if not r.readU32(inner): return false
    for _ in 0 ..< inner:
      var value: string
      if not r.readString(value): return false
      entry.values.add(value)
    # A ROW WHOSE COLUMNS AND VALUES DISAGREE IN LENGTH IS REFUSED, not
    # zipped as far as it goes. RunQuota does not know what these mean, so
    # it cannot repair a mispairing -- and a silently truncated payload is
    # a product's fact turned into a different fact.
    if entry.columns.len != entry.values.len: return false
    extensionRows.add(entry)

  var diag: Diagnostic
  if not r.readDiagnostic(diag): return false
  if r.remaining > 0:
    var anyNeed = false
    for entry in distributions.mitems:
      if not r.readU64(entry.needRuns): return false
      if not r.readU64(entry.needBytesMax): return false
      # A need that no run stands behind is no figure.
      if entry.needRuns == 0 and entry.needBytesMax != 0: return false
      if entry.needRuns > 0: anyNeed = true
    if not anyNeed: return false
  if r.remaining != 0: return false
  msg = StatsResponseMessage(
    subject: StatsSubject(int(subjectRaw)),
    statsKey: statsKey,
    knowledge: StatsKnowledgeWire(int(knowledgeRaw)),
    scopeApplied: StatsScopeWire(int(scopeRaw)),
    spanApplied: ProfileSpanWire(int(spanRaw)),
    ownerUidPresent: ownerUidPresent,
    ownerUid: ownerUid,
    captureEnabled: captureEnabled,
    distributions: distributions,
    executions: executions,
    rankings: rankings,
    extensionRows: extensionRows,
    diagnostic: diag
  )
  true

proc encodeInspectionRequest*(msg: InspectionRequestMessage): string =
  var w = writer()
  w.writeString(msg.subject)
  w.writeU64(msg.sessionId.value)
  if msg.acceptsParts:
    w.writeU8(1)
  w.data

proc decodeInspectionRequest*(payload: string;
    msg: var InspectionRequestMessage): bool =
  var r = reader(payload)
  var subject: string
  var sessionRaw: uint64
  if not r.readString(subject): return false
  if not r.readU64(sessionRaw): return false
  var parts = 0'u8
  if r.remaining != 0:
    if not r.readU8(parts) or parts != 1: return false
  if r.remaining != 0: return false
  msg = InspectionRequestMessage(subject: subject,
    sessionId: sessionId(sessionRaw), acceptsParts: parts == 1)
  true

proc encodeInspectionResponse*(msg: InspectionResponseMessage): string =
  var w = writer()
  w.writeString(msg.json)
  if msg.inParts:
    w.writeU8(if msg.more: 1 else: 0)
  w.data

iterator inspectionAnswer*(request: InspectionRequestMessage;
    json: string): InspectionResponseMessage =
  ## The messages that answer ``request`` with ``json``: parts of at most
  ## `InspectionPartBytes` for a client that joins them, else one message.
  if not request.acceptsParts:
    yield InspectionResponseMessage(json: json)
  else:
    var start = 0
    while true:
      let stop = min(start + InspectionPartBytes, json.len)
      yield InspectionResponseMessage(json: json[start ..< stop],
        inParts: true, more: stop < json.len)
      if stop >= json.len:
        break
      start = stop

proc decodeInspectionResponse*(payload: string;
    msg: var InspectionResponseMessage): bool =
  var r = reader(payload)
  var json: string
  if not r.readString(json): return false
  let inParts = r.remaining != 0
  var more = 0'u8
  if inParts:
    if not r.readU8(more) or more > 1: return false
    # A part that says more follows and carries nothing would let an answer
    # go on for ever.
    if more == 1 and json.len == 0: return false
  if r.remaining != 0: return false
  msg = InspectionResponseMessage(json: json, inParts: inParts,
    more: more == 1)
  true

proc inspectionStatusJson*(status: DaemonStatusMessage): string =
  "{" &
    "\"active_sessions\":" & $status.activeSessions & "," &
    "\"active_leases\":" & $status.activeLeases & "," &
    "\"queued_leases\":" & $status.queuedLeases & "," &
    "\"supervisor_lost_leases\":" & $status.supervisorLostLeases & "," &
    "\"finished_leases\":" & $status.finishedLeases & "," &
    "\"total_granted\":" & $status.totalGranted & "," &
    "\"total_finished\":" & $status.totalFinished &
  "}"

proc encodeHostConfigReloaded*(msg: HostConfigReloadedMessage): string =
  var w = writer()
  w.writeString(msg.configPath)
  w.writeString(msg.sourcePath)
  w.writeU64(msg.memoryBytes)
  w.writeU32(msg.cpuMilli)
  w.writeU32(uint32(msg.pools.len))
  for pool in msg.pools:
    w.writeString(pool.name)
    w.writeU32(pool.units)
  w.writeU32(uint32(msg.pinnedByFlags.len))
  for key in msg.pinnedByFlags:
    w.writeString(key)
  w.writeU32(msg.promotedLeases)
  w.writeU64(msg.memoryInUse)
  w.writeU32(msg.cpuInUse)
  w.data

proc encodeDeclarePools*(msg: DeclarePoolsMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU32(uint32(msg.pools.len))
  for pool in msg.pools:
    w.writeString(pool.name)
    w.writeU32(pool.units)
  w.data

proc decodeDeclarePools*(payload: string; msg: var DeclarePoolsMessage): bool =
  var r = reader(payload)
  var decoded: DeclarePoolsMessage
  var id: uint64
  if not r.readU64(id): return false
  decoded.sessionId = sessionId(id)
  var count: uint32
  if not r.readU32(count): return false
  for _ in 0'u32 ..< count:
    var pool: NamedPoolCapWire
    if not r.readString(pool.name): return false
    if not r.readU32(pool.units): return false
    decoded.pools.add(pool)
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodePoolsDeclared*(msg: PoolsDeclaredMessage): string =
  var w = writer()
  w.writeU32(uint32(msg.pools.len))
  for pool in msg.pools:
    w.writeString(pool.name)
    w.writeU32(pool.declared)
    w.writeU32(pool.inForce)
    w.writeString(pool.source)
  w.writeU32(msg.promotedLeases)
  w.data

proc decodePoolsDeclared*(payload: string;
    msg: var PoolsDeclaredMessage): bool =
  var r = reader(payload)
  var decoded: PoolsDeclaredMessage
  var count: uint32
  if not r.readU32(count): return false
  for _ in 0'u32 ..< count:
    var pool: DeclaredPoolWire
    if not r.readString(pool.name): return false
    if not r.readU32(pool.declared): return false
    if not r.readU32(pool.inForce): return false
    if not r.readString(pool.source): return false
    decoded.pools.add(pool)
  if not r.readU32(decoded.promotedLeases): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc decodeHostConfigReloaded*(payload: string;
    msg: var HostConfigReloadedMessage): bool =
  var r = reader(payload)
  var decoded: HostConfigReloadedMessage
  if not r.readString(decoded.configPath): return false
  if not r.readString(decoded.sourcePath): return false
  if not r.readU64(decoded.memoryBytes): return false
  if not r.readU32(decoded.cpuMilli): return false
  var poolCount: uint32
  if not r.readU32(poolCount): return false
  for _ in 0'u32 ..< poolCount:
    var pool: NamedPoolCapWire
    if not r.readString(pool.name): return false
    if not r.readU32(pool.units): return false
    decoded.pools.add(pool)
  var pinnedCount: uint32
  if not r.readU32(pinnedCount): return false
  for _ in 0'u32 ..< pinnedCount:
    var key: string
    if not r.readString(key): return false
    decoded.pinnedByFlags.add(key)
  if not r.readU32(decoded.promotedLeases): return false
  if not r.readU64(decoded.memoryInUse): return false
  if not r.readU32(decoded.cpuInUse): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeRetireDaemon*(msg: RetireDaemonMessage): string =
  var w = writer()
  w.writeString(msg.expectedImageDigest)
  w.writeString(msg.reason)
  w.data

proc decodeRetireDaemon*(payload: string; msg: var RetireDaemonMessage): bool =
  var r = reader(payload)
  var decoded: RetireDaemonMessage
  if not r.readString(decoded.expectedImageDigest): return false
  if not r.readString(decoded.reason): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeDaemonRetirement*(msg: DaemonRetirementMessage): string =
  var w = writer()
  w.writeU8(uint8(ord(msg.decision)))
  w.writeU64(msg.daemonProcessId)
  w.writeString(msg.daemonImageDigest)
  w.writeU32(msg.otherConnections)
  w.writeString(msg.detail)
  w.data

proc decodeDaemonRetirement*(payload: string;
                             msg: var DaemonRetirementMessage): bool =
  ## Refuses a decision ordinal this build does not know rather than reading
  ## it as one it does: a client that mistook an unknown answer for
  ## `retirementRetiring` would wait for an exit that is not coming.
  var r = reader(payload)
  var decoded: DaemonRetirementMessage
  var decision: uint8
  if not r.readU8(decision): return false
  if decision > uint8(ord(high(RetirementDecision))): return false
  decoded.decision = RetirementDecision(decision)
  if not r.readU64(decoded.daemonProcessId): return false
  if not r.readString(decoded.daemonImageDigest): return false
  if not r.readU32(decoded.otherConnections): return false
  if not r.readString(decoded.detail): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeReleaseLostLease*(msg: ReleaseLostLeaseMessage): string =
  var w = writer()
  w.writeU64(msg.leaseId.value)
  if msg.force: w.writeU8(1'u8)
  w.data

proc decodeReleaseLostLease*(payload: string;
                             msg: var ReleaseLostLeaseMessage): bool =
  ## `force` is one more byte, 1, and is there only when it is asked for: a
  ## daemon from before it refuses such a request instead of taking it for
  ## one without.
  var r = reader(payload)
  var raw: uint64
  var force = 0'u8
  if not r.readU64(raw): return false
  if r.remaining > 0 and (not r.readU8(force) or force != 1'u8): return false
  if r.remaining != 0: return false
  msg = ReleaseLostLeaseMessage(leaseId: leaseId(raw), force: force == 1'u8)
  true

proc encodeLostLeaseRelease*(msg: LostLeaseReleaseMessage): string =
  var w = writer()
  w.writeU8(uint8(ord(msg.outcome)))
  w.writeString(msg.detail)
  w.data

proc decodeLostLeaseRelease*(payload: string;
                             msg: var LostLeaseReleaseMessage): bool =
  ## Refuses an outcome this build does not know: read as another one it
  ## could be taken for a release that did not happen.
  var r = reader(payload)
  var outcome: uint8
  var decoded: LostLeaseReleaseMessage
  if not r.readU8(outcome): return false
  if outcome > uint8(ord(high(LostLeaseReleaseOutcome))): return false
  decoded.outcome = LostLeaseReleaseOutcome(outcome)
  if not r.readString(decoded.detail) or r.remaining != 0: return false
  msg = decoded
  true

proc retirementWord*(decision: RetirementDecision): string =
  ## The decision as an operator reads it in the daemon's log.
  case decision
  of retirementRetiring: "retiring"
  of retirementCurrent: "current"
  of retirementRefused: "refused"
  of retirementManaged: "managed"
  of retirementDeclined: "declined"

proc encodeLeaseGrowRequest*(msg: LeaseGrowRequestMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeU32(msg.cpuWantedMilli)
  w.data

proc decodeLeaseGrowRequest*(payload: string;
                             msg: var LeaseGrowRequestMessage): bool =
  var r = reader(payload)
  var sessionRaw, leaseRaw: uint64
  var wanted: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readU32(wanted): return false
  if r.remaining != 0: return false
  msg = LeaseGrowRequestMessage(sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw), cpuWantedMilli: wanted)
  true

proc encodeLeaseResized*(msg: LeaseResizedMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeU32(msg.cpuCurrentMilli)
  w.data

proc decodeLeaseResized*(payload: string;
                         msg: var LeaseResizedMessage): bool =
  var r = reader(payload)
  var sessionRaw, leaseRaw: uint64
  var current: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readU32(current): return false
  if r.remaining != 0: return false
  msg = LeaseResizedMessage(sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw), cpuCurrentMilli: current)
  true

proc encodeLeaseNarrow*(msg: LeaseNarrowMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeU32(msg.cpuTargetMilli)
  w.data

proc decodeLeaseNarrow*(payload: string; msg: var LeaseNarrowMessage): bool =
  var r = reader(payload)
  var sessionRaw, leaseRaw: uint64
  var target: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readU32(target): return false
  if r.remaining != 0: return false
  msg = LeaseNarrowMessage(sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw), cpuTargetMilli: target)
  true

proc encodeDeclareLeasePlan*(msg: DeclareLeasePlanMessage): string =
  ## A u32 count, then (cpu_milli u32, expected_millis u32) per phase.
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeU32(uint32(msg.phases.len))
  for phase in msg.phases:
    w.writeU32(phase.cpuMilli)
    w.writeU32(phase.expectedMillis)
  w.data

proc decodeDeclareLeasePlan*(payload: string;
                             msg: var DeclareLeasePlanMessage): bool =
  ## Refuses more than `MaxLeasePlanPhases` phases before reading them, so a
  ## count from the wire never sizes an allocation, and refuses a payload
  ## whose length disagrees with its count.
  var r = reader(payload)
  var sessionRaw, leaseRaw: uint64
  var count: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readU32(count): return false
  if count > uint32(MaxLeasePlanPhases): return false
  var phases = newSeqOfCap[LeasePlanPhase](int(count))
  for _ in 0'u32 ..< count:
    var phase: LeasePlanPhase
    if not r.readU32(phase.cpuMilli): return false
    if not r.readU32(phase.expectedMillis): return false
    phases.add(phase)
  if r.remaining != 0: return false
  msg = DeclareLeasePlanMessage(sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw), phases: phases)
  true

proc encodeLeaseResize*(msg: LeaseResizeMessage): string =
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU64(msg.leaseId.value)
  w.writeU32(msg.cpuTargetMilli)
  w.writeU32(msg.cpuChargedMilli)
  w.data

proc decodeLeaseResize*(payload: string; msg: var LeaseResizeMessage): bool =
  var r = reader(payload)
  var sessionRaw, leaseRaw: uint64
  var target, charged: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readU64(leaseRaw): return false
  if not r.readU32(target): return false
  if not r.readU32(charged): return false
  if r.remaining != 0: return false
  msg = LeaseResizeMessage(sessionId: sessionId(sessionRaw),
    leaseId: leaseId(leaseRaw), cpuTargetMilli: target,
    cpuChargedMilli: charged)
  true

# ---------------------------------------------------------------------------
# Build-wait pressure (`PressureMinor`)
# ---------------------------------------------------------------------------

const pressureQueueOnlyBit = 1'u32
  ## Bit 0 of a report's flags. The other bits are reserved and ignored, so
  ## a later minor can add a flag an older daemon reads as absent.

proc encodePressureReport*(msg: PressureReportMessage): string =
  ## At most ``MaxPressureWaitsPerReport`` waits are written; the caller
  ## keeps the rest for its next report.
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU32(if msg.queueOnly: pressureQueueOnlyBit else: 0'u32)
  w.writeU64(msg.wallMicros)
  w.writeU64(msg.someMicros)
  w.writeU64(msg.fullMicros)
  let count = min(msg.waits.len, MaxPressureWaitsPerReport)
  w.writeU32(uint32(count))
  for i in 0 ..< count:
    w.writeU64(msg.waits[i].startedAtUnixMillis)
    w.writeU64(msg.waits[i].lengthMillis)
    w.writeU8(uint8(ord(msg.waits[i].kind)))
  w.data

proc decodePressureReport*(payload: string;
                           msg: var PressureReportMessage): bool =
  ## Structural. Refuses more than ``MaxPressureWaitsPerReport`` waits, a
  ## wait kind this side does not know, and trailing bytes. The figures
  ## themselves are clamped by the daemon, not here: a decoder cannot know
  ## how long the session has been connected.
  var r = reader(payload)
  var sessionRaw, wall, some, full: uint64
  var flags, count: uint32
  if not r.readU64(sessionRaw): return false
  if not r.readU32(flags): return false
  if not r.readU64(wall): return false
  if not r.readU64(some): return false
  if not r.readU64(full): return false
  if not r.readU32(count): return false
  if count > uint32(MaxPressureWaitsPerReport): return false
  var waits = newSeqOfCap[PressureWait](int(count))
  for i in 0 ..< int(count):
    var started, length: uint64
    var kind: uint8
    if not r.readU64(started): return false
    if not r.readU64(length): return false
    if not r.readU8(kind): return false
    if int(kind) > ord(high(PressureWaitKind)): return false
    waits.add(PressureWait(startedAtUnixMillis: started,
      lengthMillis: length, kind: PressureWaitKind(int(kind))))
  if r.remaining != 0: return false
  msg = PressureReportMessage(sessionId: sessionId(sessionRaw),
    queueOnly: (flags and pressureQueueOnlyBit) != 0'u32,
    wallMicros: wall, someMicros: some, fullMicros: full, waits: waits)
  true

proc encodeDeclareIdentity*(msg: DeclareIdentityMessage): string =
  ## `session_id` (u64), `kind` (u8), `id`, then the kind's content: a
  ## repository's `canonical_remote`, or a task's `repository_id`,
  ## `task_kind` and `name`.
  var w = writer()
  w.writeU64(msg.sessionId.value)
  w.writeU8(uint8(ord(msg.kind)))
  w.writeString(msg.id)
  case msg.kind
  of ikRepository:
    w.writeString(msg.canonicalRemote)
  of ikTask:
    w.writeString(msg.repositoryId)
    w.writeString(msg.taskKind)
    w.writeString(msg.name)
  w.data

proc decodeDeclareIdentity*(payload: string;
                            msg: var DeclareIdentityMessage): bool =
  ## Structural only: refuses an unknown kind, a string over its bound and
  ## trailing bytes. Whether the id matches the content, and whether the
  ## content is canonical, is the daemon's check (it is the one that keeps
  ## the content), not the decoder's.
  var r = reader(payload)
  var sessionRaw: uint64
  var kindRaw: uint8
  var id: string
  if not r.readU64(sessionRaw): return false
  if not r.readU8(kindRaw): return false
  if not r.readString(id): return false
  if id.len > MaxIdentityIdBytes: return false
  case kindRaw
  of uint8(ord(ikRepository)):
    var remote: string
    if not r.readString(remote): return false
    if remote.len > MaxCanonicalRemoteBytes: return false
    if r.remaining != 0: return false
    msg = DeclareIdentityMessage(sessionId: sessionId(sessionRaw), id: id,
      kind: ikRepository, canonicalRemote: remote)
  of uint8(ord(ikTask)):
    var repository, taskKind, name: string
    if not r.readString(repository): return false
    if repository.len > MaxIdentityIdBytes: return false
    if not r.readString(taskKind): return false
    if taskKind.len > MaxTaskKindBytes: return false
    if not r.readString(name): return false
    if name.len > MaxTaskNameBytes: return false
    if r.remaining != 0: return false
    msg = DeclareIdentityMessage(sessionId: sessionId(sessionRaw), id: id,
      kind: ikTask, repositoryId: repository, taskKind: taskKind, name: name)
  else:
    return false
  true

proc encodeQueryPressure*(msg: QueryPressureMessage): string =
  var w = writer()
  w.writeU8(uint8(ord(msg.scope)))
  w.writeString(msg.groupName)
  w.data

proc decodeQueryPressure*(payload: string;
                          msg: var QueryPressureMessage): bool =
  var r = reader(payload)
  var scope: uint8
  var name: string
  if not r.readU8(scope): return false
  if int(scope) > ord(high(PressureScope)): return false
  if not r.readString(name): return false
  if r.remaining != 0: return false
  msg = QueryPressureMessage(scope: PressureScope(int(scope)), groupName: name)
  true

proc encodePressureAnswer*(msg: PressureAnswerMessage): string =
  var w = writer()
  w.writeString(msg.json)
  w.data

proc decodePressureAnswer*(payload: string;
                           msg: var PressureAnswerMessage): bool =
  var r = reader(payload)
  var json: string
  if not r.readString(json): return false
  if r.remaining != 0: return false
  msg = PressureAnswerMessage(json: json)
  true

proc encodeQuerySizing*(msg: QuerySizingMessage): string =
  var w = writer()
  w.writeU8(uint8(ord(msg.what)))
  w.writeString(msg.project)
  w.writeString(msg.entryPoint)
  let count = min(msg.cpus.len, MaxSizingCpuCounts)
  w.writeU16(uint16(count))
  for i in 0 ..< count:
    w.writeU32(msg.cpus[i])
  w.writeU32(msg.quantilePpm)
  w.writeU64(msg.sinceMillis)
  var flags = 0'u8
  if msg.allProfiles: flags = flags or 1'u8
  if msg.allUsers: flags = flags or 2'u8
  w.writeU8(flags)
  w.writeU8(uint8(ord(msg.redaction)))
  w.writeU32(msg.offset)
  w.data

proc decodeQuerySizing*(payload: string; msg: var QuerySizingMessage): bool =
  ## Structural only: whether a project was named where one is needed, and
  ## whether each N is usable, is the daemon's to answer with a diagnostic.
  var r = reader(payload)
  var decoded: QuerySizingMessage
  var whatRaw, flags, redactionRaw: uint8
  var count: uint16
  if not r.readU8(whatRaw): return false
  if whatRaw > uint8(ord(high(SizingWhat))): return false
  decoded.what = SizingWhat(int(whatRaw))
  if not r.readString(decoded.project): return false
  if not r.readString(decoded.entryPoint): return false
  if decoded.project.len > MaxSizingDeclarationBytes or
      decoded.entryPoint.len > MaxSizingDeclarationBytes:
    return false
  if not r.readU16(count): return false
  if int(count) > MaxSizingCpuCounts: return false
  for _ in 0 ..< int(count):
    var n: uint32
    if not r.readU32(n): return false
    decoded.cpus.add(n)
  if not r.readU32(decoded.quantilePpm): return false
  if decoded.quantilePpm > 1_000_000'u32: return false
  if not r.readU64(decoded.sinceMillis): return false
  if not r.readU8(flags): return false
  if (flags and not 3'u8) != 0'u8: return false
  decoded.allProfiles = (flags and 1'u8) != 0'u8
  decoded.allUsers = (flags and 2'u8) != 0'u8
  if not r.readU8(redactionRaw): return false
  if redactionRaw > uint8(ord(high(SizingRedaction))): return false
  decoded.redaction = SizingRedaction(int(redactionRaw))
  if not r.readU32(decoded.offset): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeSizingAnswer*(msg: SizingAnswerMessage): string =
  var w = writer()
  w.writeString(msg.json)
  w.data

proc decodeSizingAnswer*(payload: string; msg: var SizingAnswerMessage): bool =
  var r = reader(payload)
  if not r.readString(msg.json): return false
  r.remaining == 0

# ---------------------------------------------------------------------------
# Fleet export (`FleetExportMinor`)
# ---------------------------------------------------------------------------

proc encodeExportSince*(msg: ExportSinceMessage): string =
  var w = writer()
  w.writeU32(msg.maxEntries)
  w.data

proc decodeExportSince*(payload: string; msg: var ExportSinceMessage): bool =
  var r = reader(payload)
  var decoded: ExportSinceMessage
  if not r.readU32(decoded.maxEntries): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeExportAnswer*(msg: ExportAnswerMessage): string =
  var w = writer()
  w.writeU64(msg.firstSeq)
  w.writeU64(msg.lastSeq)
  w.writeBool(msg.remaining)
  w.writeU32(uint32(msg.artifacts.len))
  for artifact in msg.artifacts:
    w.writeBytes(artifact.consentClass)
    w.writeBytes(artifact.policy)
    w.writeBytes(artifact.path)
    w.writeU64(artifact.sizeBytes)
    w.writeBytes(artifact.digest)
    w.writeU64(artifact.rows)
  w.writeU32(uint32(msg.unshippedPruned.len))
  for (table, rows) in msg.unshippedPruned:
    w.writeBytes(table)
    w.writeU64(rows)
  w.data

proc decodeExportAnswer*(payload: string; msg: var ExportAnswerMessage): bool =
  ## Bounded: at most `MaxExportArtifacts` artifacts and
  ## `MaxExportPrunedTables` pruned counts, so a peer cannot make the
  ## reader allocate without limit.
  var r = reader(payload)
  var decoded: ExportAnswerMessage
  if not r.readU64(decoded.firstSeq): return false
  if not r.readU64(decoded.lastSeq): return false
  if not r.readBool(decoded.remaining): return false
  var count: uint32
  if not r.readU32(count): return false
  if count > uint32(MaxExportArtifacts): return false
  for _ in 0'u32 ..< count:
    var artifact: ExportArtifactWire
    if not r.readBytes(artifact.consentClass): return false
    if not r.readBytes(artifact.policy): return false
    if not r.readBytes(artifact.path): return false
    if not r.readU64(artifact.sizeBytes): return false
    if not r.readBytes(artifact.digest): return false
    if not r.readU64(artifact.rows): return false
    decoded.artifacts.add(artifact)
  if not r.readU32(count): return false
  if count > uint32(MaxExportPrunedTables): return false
  for _ in 0'u32 ..< count:
    var table: string
    var rows: uint64
    if not r.readBytes(table): return false
    if not r.readU64(rows): return false
    decoded.unshippedPruned.add((table, rows))
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeAckExport*(msg: AckExportMessage): string =
  var w = writer()
  w.writeU64(msg.seq)
  w.writeBool(msg.failed)
  w.writeBytes(msg.error)
  w.writeU64(msg.nextAttemptAtUnixMillis)
  w.data

proc decodeAckExport*(payload: string; msg: var AckExportMessage): bool =
  var r = reader(payload)
  var decoded: AckExportMessage
  if not r.readU64(decoded.seq): return false
  if not r.readBool(decoded.failed): return false
  if not r.readBytes(decoded.error): return false
  if not r.readU64(decoded.nextAttemptAtUnixMillis): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeBackfillJournal*(msg: BackfillJournalMessage): string =
  var w = writer()
  w.writeU64(uint64(max(0'i64, msg.sinceUnixMillis)))
  w.data

proc decodeBackfillJournal*(payload: string;
                            msg: var BackfillJournalMessage): bool =
  ## An instant past `int64` is refused, not wrapped.
  var r = reader(payload)
  var since: uint64
  if not r.readU64(since): return false
  if since > uint64(high(int64)): return false
  if r.remaining != 0: return false
  msg = BackfillJournalMessage(sinceUnixMillis: int64(since))
  true

proc encodeBackfillAnswer*(msg: BackfillAnswerMessage): string =
  var w = writer()
  w.writeU64(msg.entries)
  w.writeU64(uint64(max(0'i64, msg.oldestStartedAtUnixMillis)))
  w.data

proc decodeBackfillAnswer*(payload: string;
                           msg: var BackfillAnswerMessage): bool =
  var r = reader(payload)
  var decoded: BackfillAnswerMessage
  var oldest: uint64
  if not r.readU64(decoded.entries): return false
  if not r.readU64(oldest): return false
  if oldest > uint64(high(int64)): return false
  if r.remaining != 0: return false
  decoded.oldestStartedAtUnixMillis = int64(oldest)
  msg = decoded
  true

proc encodeShareConsent*(msg: ShareConsentMessage): string =
  var w = writer()
  w.writeBool(msg.on)
  w.data

proc decodeShareConsent*(payload: string; msg: var ShareConsentMessage): bool =
  ## One flag byte, 0 or 1, and nothing else: no owner travels.
  var r = reader(payload)
  var flag: uint8
  if not r.readU8(flag): return false
  if flag > 1'u8: return false
  if r.remaining != 0: return false
  msg = ShareConsentMessage(on: flag == 1'u8)
  true

proc encodeShareAnswer*(msg: ShareAnswerMessage): string =
  var w = writer()
  w.writeBool(msg.sharing)
  w.writeU64(uint64(max(0'i64, msg.sinceUnixMillis)))
  w.writeBool(msg.erasurePending)
  w.data

proc decodeShareAnswer*(payload: string; msg: var ShareAnswerMessage): bool =
  ## An instant past `int64` is refused, not wrapped.
  var r = reader(payload)
  var decoded: ShareAnswerMessage
  var since: uint64
  if not r.readBool(decoded.sharing): return false
  if not r.readU64(since): return false
  if since > uint64(high(int64)): return false
  if not r.readBool(decoded.erasurePending): return false
  if r.remaining != 0: return false
  decoded.sinceUnixMillis = int64(since)
  msg = decoded
  true

# ---------------------------------------------------------------------------
# Benchmark records (`RecordBenchmarkMinor`)
# ---------------------------------------------------------------------------

const
  benchmarkResultsMax* = 1024
    ## Results per record, as the store bounds them.
  benchmarkTextMax* = 256
    ## A metric, unit, shape, verdict, condition gap, task, run, commit or
    ## ref, and an answer's ids.
  benchmarkExtraMax* = 4096
  benchmarkTokenMax* = 8192

proc readBounded(r: var BinaryReader; value: var string; limit: int): bool =
  if not r.readString(value): return false
  value.len <= limit

proc encodeRecordBenchmark*(msg: RecordBenchmarkMessage): string =
  var w = writer()
  w.writeString(msg.taskId)
  w.writeString(msg.runId)
  w.writeString(msg.gitCommit)
  w.writeString(msg.gitRef)
  w.writeBool(msg.correctness)
  w.writeString(msg.oidcJwt)
  w.writeU32(uint32(msg.results.len))
  for r in msg.results:
    w.writeString(r.metric)
    w.writeString(r.unit)
    w.writeU64(cast[uint64](r.value))
    w.writeBool(r.bigger)
    w.writeU64(r.samples)
    w.writeString(r.shape)
    w.writeString(r.verdict)
    w.writeString(r.conditionGap)
    w.writeString(r.extra)
  w.data

proc decodeRecordBenchmark*(payload: string;
                            msg: var RecordBenchmarkMessage): bool =
  ## Every string within its bound, at most `benchmarkResultsMax` results,
  ## a finite value, flags 0 or 1, and nothing left over. What the store
  ## also requires (a metric once, at least one sample) is the daemon's
  ## to refuse with a reason.
  var r = reader(payload)
  var decoded: RecordBenchmarkMessage
  var flag: uint8
  if not r.readBounded(decoded.taskId, benchmarkTextMax): return false
  if not r.readBounded(decoded.runId, benchmarkTextMax): return false
  if not r.readBounded(decoded.gitCommit, benchmarkTextMax): return false
  if not r.readBounded(decoded.gitRef, benchmarkTextMax): return false
  if not r.readU8(flag) or flag > 1'u8: return false
  decoded.correctness = flag == 1'u8
  if not r.readBounded(decoded.oidcJwt, benchmarkTokenMax): return false
  var count: uint32
  if not r.readU32(count): return false
  if count > uint32(benchmarkResultsMax): return false
  for _ in 0'u32 ..< count:
    var e: BenchmarkResultWire
    var bits: uint64
    if not r.readBounded(e.metric, benchmarkTextMax): return false
    if not r.readBounded(e.unit, benchmarkTextMax): return false
    if not r.readU64(bits): return false
    e.value = cast[float64](bits)
    if e.value != e.value or e.value == Inf or e.value == NegInf:
      return false
    if not r.readU8(flag) or flag > 1'u8: return false
    e.bigger = flag == 1'u8
    if not r.readU64(e.samples): return false
    if not r.readBounded(e.shape, benchmarkTextMax): return false
    if not r.readBounded(e.verdict, benchmarkTextMax): return false
    if not r.readBounded(e.conditionGap, benchmarkTextMax): return false
    if not r.readBounded(e.extra, benchmarkExtraMax): return false
    decoded.results.add(e)
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeBenchmarkRecorded*(msg: BenchmarkRecordedMessage): string =
  var w = writer()
  w.writeString(msg.recordId)
  w.writeString(msg.hostId)
  w.writeString(msg.hardwareId)
  w.writeBool(msg.attestable)
  w.data

proc decodeBenchmarkRecorded*(payload: string;
                              msg: var BenchmarkRecordedMessage): bool =
  var r = reader(payload)
  var decoded: BenchmarkRecordedMessage
  var flag: uint8
  if not r.readBounded(decoded.recordId, benchmarkTextMax): return false
  if not r.readBounded(decoded.hostId, benchmarkTextMax): return false
  if not r.readBounded(decoded.hardwareId, benchmarkTextMax): return false
  if not r.readU8(flag) or flag > 1'u8: return false
  decoded.attestable = flag == 1'u8
  if r.remaining != 0: return false
  msg = decoded
  true

# ---------------------------------------------------------------------------
# Declared memory growth (`MemoryCapMinor`)
# ---------------------------------------------------------------------------

proc encodeExpectGrowth*(msg: ExpectGrowthMessage): string =
  var w = writer()
  w.writeBytes(msg.commandStatsId)
  w.writeU8(uint8(ord(msg.action)))
  w.writeU64(msg.sizeBytes)
  w.data

proc decodeExpectGrowth*(payload: string; msg: var ExpectGrowthMessage): bool =
  ## Structural. An over-long command id is NOT truncated here, unlike a
  ## lease request's: there it is a grouping hint, here it names the row a
  ## declaration is written to, and a truncated id would declare growth for
  ## a different command. The daemon refuses it with a diagnostic.
  var r = reader(payload)
  var decoded: ExpectGrowthMessage
  var actionRaw: uint8
  if not r.readBytes(decoded.commandStatsId): return false
  # Repaired, so a declaration names the row a lease request with the same
  # bytes is grouped under; the length is still the daemon's to refuse.
  decoded.commandStatsId = repairedUtf8(decoded.commandStatsId)
  if not r.readU8(actionRaw): return false
  if actionRaw > uint8(ord(high(ExpectGrowthAction))): return false
  decoded.action = ExpectGrowthAction(int(actionRaw))
  if not r.readU64(decoded.sizeBytes): return false
  if r.remaining != 0: return false
  msg = decoded
  true

proc encodeGrowthExpectation*(msg: GrowthExpectationMessage): string =
  var w = writer()
  w.writeBool(msg.found)
  w.writeU64(msg.maxObservedPeakBytes)
  w.writeU64(msg.declaredCapBytes)
  w.writeU64(msg.declaredByUid)
  w.writeU64(msg.declaredUnixMillis)
  w.writeU64(msg.lastBreachCapBytes)
  w.writeU64(msg.lastBreachPeakBytes)
  w.writeU64(msg.lastBreachUnixMillis)
  w.writeU64(msg.conservativeMemoryBytes)
  w.writeU32(msg.factorMilli)
  w.data

proc decodeGrowthExpectation*(payload: string;
    msg: var GrowthExpectationMessage): bool =
  var r = reader(payload)
  var decoded: GrowthExpectationMessage
  if not r.readBool(decoded.found): return false
  if not r.readU64(decoded.maxObservedPeakBytes): return false
  if not r.readU64(decoded.declaredCapBytes): return false
  if not r.readU64(decoded.declaredByUid): return false
  if not r.readU64(decoded.declaredUnixMillis): return false
  if not r.readU64(decoded.lastBreachCapBytes): return false
  if not r.readU64(decoded.lastBreachPeakBytes): return false
  if not r.readU64(decoded.lastBreachUnixMillis): return false
  if not r.readU64(decoded.conservativeMemoryBytes): return false
  if not r.readU32(decoded.factorMilli): return false
  if r.remaining != 0: return false
  msg = decoded
  true

