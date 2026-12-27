## The lease file: running leases carried across a daemon restart.
##
## The user book's "Running leases across a restart" describes it; this
## module is the file. A process started under a lease keeps running when
## the daemon that leased it crashes, is upgraded, idles out or retires, so the next daemon
## must charge it. The daemon therefore records every running lease -- the
## resources it charges, its owner, and the child's identity (pid and start
## stamp, the pair § Supervisor-Lost Orphan Policy judges) -- in a
## shared-memory file whose lifetime is independent of the daemon process.
## The next daemon reads it, charges each committed record as a
## `supervisor_lost` lease, and the orphan policy releases the ones whose
## process is gone.
##
## WHY SHARED MEMORY AND NOT A WRITE PER LEASE. A store on the admission path
## was ruled out (§ Learned Estimate Store), and an asynchronous write can
## lose the newest leases at a crash. A `MAP_SHARED` mapping of a file costs
## a few stores per lease and survives the process that wrote it: the kernel
## owns the pages, so a SIGKILL loses nothing that was stored. It does not
## survive a reboot, and does not need to: a reboot ends every lease.
##
## WHERE: `<socket>.leases`, beside the endpoint in the verified rendezvous
## directory (`runquota_ipc.defaultLeaseFilePath`).
##
## THE SEGMENT CONVENTIONS (the conventions every segment of `nim-shm-lease`
## obeys), each from `nim-shm-lease` where it has
## a helper: publish-before-write (built under a temporary name, magic
## release-stored last, then renamed into place), backing before mapping
## (`shm_lease/backing.allocateBacking`), anchoring (boot id, owner pid and
## start time from `shm_lease/anchor`), page-size awareness
## (`shm_lease/waitword.pageSize`) and a per-segment format version.
##
## THE LAYOUT IS AN ON-DISK CONTRACT, kept across upgrades like a file
## format: a daemon reads every version an earlier release wrote, a new
## version only APPENDS fields, and a version a daemon does not know -- in the
## header or in any record -- makes it grant nothing rather than guess. The
## layout is restated, independently, by
## `tests/integration/t_unreadable_lease_file_grants_nothing.nim`, which
## writes a file byte by byte; change one and the other must follow.
##
## Format version 1, host byte order:
##
## Header (`HeaderSize`, 256 bytes). The first four fields are FIXED FOR EVERY
## VERSION, so a daemon can name the version and the boot of a file it
## otherwise cannot read:
##
## ====== ===== ==========================================================
## offset type  field
## ====== ===== ==========================================================
##  0     u64   magic `RQLEASE1`, release-stored last
##  8     u32   format version
## 12     u32   header size (slots start here)
## 16     u64   boot id (`shm_lease/anchor.bootId`)
## 24     u64   daemon-run identifier of the writer
## 32     u64   owner pid
## 40     u64   owner start time
## 48     u32   slot size
## 52     u32   slot count
## 56     u64   file size
## ====== ===== ==========================================================
##
## Slot `i` at `headerSize + i * slotSize`:
##
## ====== ===== ==========================================================
##  0     u32   state: 0 free, 1 taken (granted; no child), 2 committed
##  4     u32   charged CPU, milli -- the one field that changes while the
##              record is committed (a resized lease), so it is stored
##              atomically and left out of the checksum
##  8     u64   checksum: FNV-1a 64 over bytes [16, slot size)
## 16     u32   record version
## 20     u32   fixed size: where the string region starts (96 in v1)
## 24     u64   lease id (in the writer's run)
## 32     u64   session id (in the writer's run)
## 40     u64   child pid
## 48     u64   child start stamp (0: unknown)
## 56     u64   memory bytes
## 64     u64   hard memory limit
## 72     u64   owner id (peer credentials: uid, or the SID hash)
## 80     u8    owner kind (`PeerIdentityKind` ordinal)
## 81     u8    I/O class, 82 u8 purpose, 83 u8 priority (ordinals)
## 84     u32   process count
## 88     u32   length of the string region
## 92     u32   flags: bit 0 the label was truncated, bit 1 named pools
##              were dropped for want of room, bit 2 entries follow the
##              string region
## 96     ...   machine id, class, label: each u16 length + bytes; then a
##              u16 pool count and, per pool, u16 length + name + u32 units
## ====== ===== ==========================================================
##
## ENTRIES (flag bit 2) hold what the fixed fields have no room for. They
## start where the string region ends and are not part of its length (88):
## each is a u16 kind, a u16 length (never 0) and that many bytes, without
## padding. Kind 0, or the end of the slot, ends the list. A kind is there
## at most once.
##
## THIS NEEDS NO NEW VERSION, because a daemon that does not know the flag
## reads such a record correctly: it takes the slot size from the header,
## its checksum covers the whole slot, and it judges only the bytes the
## string length names. It charges the lease and loses the entries. A new
## version would make it refuse the file and grant nothing. The slot size
## (512 bytes in files written before entries existed) is read from the
## header for the same reason.
##
## A record is COMMITTED by its state word, written with release ordering
## after every other field: a reader that sees state 2 sees the identity
## written before it. A record without the mark holds no child identity and
## is released on reload. The daemon commits before it answers `LeaseRunning`.

import std/[options, os, sets, strutils, sysrand, tables, times]

from runquota_core/types import IoClass, LeasePurpose, PriorityClass

const leaseFileSupported* = defined(linux) or defined(macosx) or
  defined(windows)

when defined(windows):
  import std/winlean
  from runquota_ipc/segment_mode import SegmentSecurity, initSegmentSecurity
elif leaseFileSupported:
  import std/posix
  from shm_lease/backing import allocateBacking
  var oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  proc cRename(source, target: cstring): cint {.
    importc: "rename", header: "<stdio.h>".}
when leaseFileSupported:
  from shm_lease/anchor import bootId, processStartTime
  from shm_lease/waitword import pageSize

const
  LeaseFileMagic* = 0x31455341454C5152'u64
    ## "RQLEASE1" in host (little-endian) byte order.
  LeaseFileFormatVersion* = 1'u32
    ## The newest header format this build writes and reads. Every older one
    ## must stay readable.
  LeaseRecordVersion* = 2'u32
    ## The newest record format this build writes and reads. Version 2
    ## appends a lease's ORIGIN (the daemon run and lease id it was granted
    ## under, kept across every restart) and, for a sub-lease, its parent's
    ## lease id in the same file. Version 1 records stay readable.
  HeaderSize* = 256
  SlotSize* = 1024
    ## What this build writes. A file is read at the size its header names.
  OldestSlotSize* = 512
    ## What every release before the entries writes. The machine id and class
    ## must fit it (`fitsRecord`): such a release, started on this file,
    ## copies them into slots of this size.
  RecordFixedSizeV1* = 96
  RecordFixedSizeV2* = 128
    ## Version 1's fixed part plus `SlotOffOriginRun`, `SlotOffOriginLease`,
    ## `SlotOffParentLease` and 8 reserved bytes.
  DefaultLeaseSlots* = 4096
    ## Records the daemon's file holds: one per granted host lease. A grant
    ## that finds no free slot waits as one that does not fit the budget
    ## does. 4096 slots of 1024 bytes is 4 MiB of the rendezvous directory's
    ## file system (tmpfs, normally).
  MaxReadableFileBytes = 256 * 1024 * 1024
    ## A file larger than this is not read at all: refused as unreadable.

  SlotFree* = 0'u32
  SlotTaken* = 1'u32
  SlotCommitted* = 2'u32

  FlagLabelTruncated* = 1'u32
  FlagPoolsDropped* = 2'u32
  FlagEntries* = 4'u32
    ## Entries follow the string region. The writer sets it from the entries
    ## it stores, whatever the record's `flags` say.

  MaxOwnerKindOrdinal* = 2
    ## `runquota_ipc.PeerIdentityKind`'s last ordinal (`peerIdentityProcess`).
    ## Kept as a number so this module does not depend on the transport; a
    ## version that adds a kind is a new record version.

  # Header offsets.
  OffMagic = 0
  OffVersion = 8
  OffHeaderSize = 12
  OffBootId = 16
  OffRunId = 24
  OffOwnerPid = 32
  OffOwnerStart = 40
  OffSlotSize = 48
  OffSlotCount = 52
  OffFileSize = 56

  # Slot offsets.
  SlotOffState = 0
  SlotOffCharge = 4
  SlotOffChecksum = 8
  SlotOffRecordVersion = 16
  SlotOffFixedSize = 20
  SlotOffLeaseId = 24
  SlotOffSessionId = 32
  SlotOffChildPid = 40
  SlotOffChildStamp = 48
  SlotOffMemory = 56
  SlotOffHardLimit = 64
  SlotOffOwnerId = 72
  SlotOffOwnerKind = 80
  SlotOffIoClass = 81
  SlotOffPurpose = 82
  SlotOffPriority = 83
  SlotOffProcessCount = 84
  SlotOffVarLength = 88
  SlotOffFlags = 92
  # Version 2.
  SlotOffOriginRun = 96
  SlotOffOriginLease = 104
  SlotOffParentLease = 112
  ChecksumFrom = 16

type
  PoolCharge* = object
    name*: string
    units*: uint32

  LeaseEntry* = object
    ## One typed addition to a record. This module knows no kind's meaning:
    ## whoever defines a kind encodes and checks its bytes.
    kind*: uint16 ## never 0, which ends the list
    bytes*: string ## never empty

  LeaseRecord* = object
    ## One running lease as the file holds it: what the next daemon charges,
    ## who owns it, and the child whose life ends it.
    leaseId*: uint64
    sessionId*: uint64
    childPid*: uint64
    childStartStamp*: uint64
    cpuMilli*: uint32
    memoryBytes*: uint64
    hardMemoryLimit*: uint64
    ownerId*: uint64
    ownerKind*: uint8
    ioClass*: IoClass
    purpose*: LeasePurpose
    priority*: PriorityClass
    processCount*: uint32
    machineId*: string
    className*: string
    label*: string
    pools*: seq[PoolCharge]
    flags*: uint32
    originRunId*: uint64
    originLeaseId*: uint64
      ## Version 2: the daemon run and lease id the lease was GRANTED under,
      ## which every `RUNQUOTA_PARENT_LEASE` naming it carries. Kept as found
      ## across restarts. Both 0 in a version-1 record.
    parentLeaseId*: uint64
      ## Version 2: for a sub-lease, its parent's lease id IN THIS FILE (the
      ## writing run's numbering); 0 for a host lease and in version 1.
    entries*: seq[LeaseEntry]
      ## Read: every entry found, of kinds this build does not know too.
      ## Written: those that fit (`entriesLeftOut` names the others).
    entryProblem*: string
      ## Read only: why the record's entries are not used although it says it
      ## has some, or "". Its other fields are valid all the same, so the
      ## lease is charged.
    recordVersion*: uint32
      ## The version the record was READ at (a reload). A write uses
      ## `LeaseRecordVersion`, unless this is 1: then the version-1 layout
      ## is written, without the version-2 fields (compatibility tests).

  LeaseFileVerdict* = enum
    lfvAbsent    ## no file: nothing to charge
    lfvOtherBoot ## a file of another boot: no lease in it can still run
    lfvRead      ## read; `records` holds every committed record
    lfvRefused   ## a version this build cannot read, or a record that
                 ## fails validation: grant nothing

  LeaseFileLoad* = object
    verdict*: LeaseFileVerdict
    records*: seq[LeaseRecord]
    foundVersion*: uint32
      ## The header's format version (0 when it could not be read at all).
    uncommitted*: int
      ## Slots taken but never committed: released on reload.
    previousRunId*: uint64
    reason*: string
      ## Why it was refused, naming the slot where one is to blame.

  LeaseFileState* = enum
    lfsOff         ## no lease file: an in-process daemon, or an endpoint
                   ## with no file system; nothing is recorded
    lfsOpen        ## mapped and recording
    lfsRefused     ## a file this build cannot read: no grant until it is
                   ## gone (or a release that reads it replaces this one)
    lfsUnavailable ## the file could not be created or mapped: no grant
                   ## until it can be (retried at each admission decision)

  LeaseFile* = object
    ## The daemon's handle on its lease file. Every write goes through the
    ## daemon lock: the daemon is the one writer, and only one daemon per
    ## endpoint maps the file (it maps it after binding the endpoint).
    path*: string
    state*: LeaseFileState
    reason*: string
    foundVersion*: uint32
    runId*: uint64
    slotCount*: int
    slotsUsed*: int
    freeSlots: seq[int32]
    size: int
    when leaseFileSupported:
      base: ptr UncheckedArray[byte]
    when leaseFileSupported and not defined(windows):
      fd: cint

# ---------------------------------------------------------------------------
# Byte access. The reader works on a copy of the file (a string); the writer
# stores through the mapping, atomically where another process may read.
# ---------------------------------------------------------------------------

proc getU16(buf: string; off: int): uint16 =
  copyMem(addr result, unsafeAddr buf[off], 2)
proc getU32(buf: string; off: int): uint32 =
  copyMem(addr result, unsafeAddr buf[off], 4)
proc getU64(buf: string; off: int): uint64 =
  copyMem(addr result, unsafeAddr buf[off], 8)

proc fnv1a64(data: ptr UncheckedArray[byte]; first, last: int): uint64 =
  ## FNV-1a, 64 bits (http://www.isthe.com/chongo/tech/comp/fnv/index.html):
  ## not a defence against tampering -- only the daemon's principal can
  ## write the file -- but a check that a record is the one its writer
  ## committed, and not bytes a torn or foreign write left behind.
  result = 14695981039346656037'u64
  for i in first ..< last:
    result = (result xor uint64(data[i])) * 1099511628211'u64

proc checksumOf(buf: string; slotStart, slotSize: int): uint64 =
  fnv1a64(cast[ptr UncheckedArray[byte]](unsafeAddr buf[0]),
    slotStart + ChecksumFrom, slotStart + slotSize)

# ---------------------------------------------------------------------------
# Reading a file an earlier daemon left
# ---------------------------------------------------------------------------

proc refused(load: var LeaseFileLoad; reason: string) =
  load.verdict = lfvRefused
  load.records.setLen(0)
  load.reason = reason

proc takeString(buf: string; at: var int; last: int;
                value: var string): bool =
  ## One length-prefixed string of a record's string region, or false when
  ## its length runs past `last`.
  if at + 2 > last: return false
  let n = int(buf.getU16(at))
  at += 2
  if at + n > last: return false
  value = buf[at ..< at + n]
  at += n
  true

func stringRoomTaken(record: LeaseRecord): int =
  ## The bytes of a record's strings that are never shortened or left out:
  ## the machine id and class, with the lengths of all three strings and the
  ## pool count.
  2 + record.machineId.len + 2 + record.className.len + 2 + 2

proc fitsRecord*(record: LeaseRecord): bool =
  ## Whether the record's machine id and class fit a slot, which is what
  ## the record cannot do without: a machine that is not named exactly would
  ## charge nothing on reload. Judged by the OLDEST slot size, so that an
  ## earlier release started on this file can copy the record too. Every
  ## machine id and class the daemon accepts is far shorter; a false here is
  ## reported, not truncated.
  record.stringRoomTaken <= OldestSlotSize - RecordFixedSizeV2

proc takeEntries(buf: string; first, last: int; record: var LeaseRecord) =
  ## The entries in `[first, last)`, the rest of a slot after its strings.
  ## ALL OR NONE: after one that cannot be right, where the next one starts
  ## is a guess. The record is still charged, because its fixed fields and
  ## strings passed their own checks.
  var at = first
  # A set, not a search: a crafted file's slot can hold very many entries.
  var known: set[uint16]
  while at + 2 <= last:
    let kind = buf.getU16(at)
    if kind == 0'u16: break
    let length = if at + 4 <= last: int(buf.getU16(at + 2)) else: 0
    if length == 0 or at + 4 + length > last:
      record.entries.setLen(0)
      record.entryProblem = "entry kind " & $kind & " has no valid length"
      return
    if kind in known:
      record.entries.setLen(0)
      record.entryProblem = "entry kind " & $kind & " is there twice"
      return
    known.incl(kind)
    record.entries.add(LeaseEntry(kind: kind,
      bytes: buf[at + 4 ..< at + 4 + length]))
    at += 4 + length
  if record.entries.len == 0:
    # Not damage: a release that does not know entries, run in between,
    # copies the flags it does not know and not what they stand for.
    record.entryProblem = "the record says it has entries and holds none, " &
      "as one does that an earlier release has rewritten"

proc parseRecord(buf: string; s, slotSize: int; index: int;
                 record: var LeaseRecord; problem: var string): bool =
  ## Read a committed record of `record.recordVersion` (1 or 2; a later
  ## version's known prefix would read the same way). False with `problem`
  ## when it fails validation.
  let minimum =
    if record.recordVersion >= 2'u32: RecordFixedSizeV2 else: RecordFixedSizeV1
  let fixedSize = int(buf.getU32(s + SlotOffFixedSize))
  if fixedSize < minimum or fixedSize > slotSize:
    problem = "slot " & $index & ": fixed size " & $fixedSize &
      " is outside " & $minimum & ".." & $slotSize
    return false
  let stored = buf.getU64(s + SlotOffChecksum)
  if stored != checksumOf(buf, s, slotSize):
    problem = "slot " & $index & ": the record's checksum does not match " &
      "its contents"
    return false
  let varLength = int(buf.getU32(s + SlotOffVarLength))
  if varLength > slotSize - fixedSize:
    problem = "slot " & $index & ": its strings run past the slot"
    return false
  let ownerKind = int(buf[s + SlotOffOwnerKind])
  let io = int(buf[s + SlotOffIoClass])
  let purpose = int(buf[s + SlotOffPurpose])
  let priority = int(buf[s + SlotOffPriority])
  if ownerKind > MaxOwnerKindOrdinal or io > ord(high(IoClass)) or
      purpose > ord(high(LeasePurpose)) or priority > ord(high(PriorityClass)):
    problem = "slot " & $index & ": an owner kind, I/O class, purpose or " &
      "priority this record version does not define"
    return false
  record.leaseId = buf.getU64(s + SlotOffLeaseId)
  record.sessionId = buf.getU64(s + SlotOffSessionId)
  record.childPid = buf.getU64(s + SlotOffChildPid)
  record.childStartStamp = buf.getU64(s + SlotOffChildStamp)
  record.cpuMilli = buf.getU32(s + SlotOffCharge)
  record.memoryBytes = buf.getU64(s + SlotOffMemory)
  record.hardMemoryLimit = buf.getU64(s + SlotOffHardLimit)
  record.ownerId = buf.getU64(s + SlotOffOwnerId)
  record.ownerKind = uint8(ownerKind)
  record.ioClass = IoClass(io)
  record.purpose = LeasePurpose(purpose)
  record.priority = PriorityClass(priority)
  record.processCount = buf.getU32(s + SlotOffProcessCount)
  record.flags = buf.getU32(s + SlotOffFlags)
  if record.recordVersion >= 2'u32:
    record.originRunId = buf.getU64(s + SlotOffOriginRun)
    record.originLeaseId = buf.getU64(s + SlotOffOriginLease)
    record.parentLeaseId = buf.getU64(s + SlotOffParentLease)
  # THE STRING REGION, every read bounded by its declared length.
  let first = s + fixedSize
  let last = first + varLength
  var at = first
  if not takeString(buf, at, last, record.machineId) or
      not takeString(buf, at, last, record.className) or
      not takeString(buf, at, last, record.label):
    problem = "slot " & $index & ": a machine id, class or label runs past " &
      "the record"
    return false
  # WHAT THIS BUILD COULD NOT WRITE AGAIN is not read. Both are copied whole
  # into its own file, in the newest record version whatever version they
  # came from, and no release writes more than its oldest slot holds.
  if not record.fitsRecord:
    problem = "slot " & $index & ": its machine id and class are longer " &
      "than any release writes"
    return false
  if at + 2 > last:
    problem = "slot " & $index & ": the pool count runs past the record"
    return false
  let pools = int(buf.getU16(at))
  at += 2
  for _ in 0 ..< pools:
    var pool: PoolCharge
    if not takeString(buf, at, last, pool.name) or at + 4 > last:
      problem = "slot " & $index & ": a named pool runs past the record"
      return false
    pool.units = buf.getU32(at)
    at += 4
    record.pools.add(pool)
  if at != last:
    problem = "slot " & $index & ": " & $(last - at) &
      " bytes of the record are not accounted for"
    return false
  if (record.flags and FlagEntries) != 0'u32:
    takeEntries(buf, last, s + slotSize, record)
  true

func labelCut*(label: string; room: int): int =
  ## Where a label longer than `room` bytes is cut: at `room`, or before the
  ## character that `room` would split. A label is UTF-8 (the daemon refuses
  ## any other), and a cut inside a character would leave a record whose
  ## label no strict reader can decode. A character is at most four bytes,
  ## so at most three continuation bytes are stepped back over. The one
  ## place a label is shortened: `layoutOf` asks it for every record.
  result = max(0, min(room, label.len))
  var back = 0
  while result > 0 and result < label.len and back < 3 and
      (ord(label[result]) and 0xC0) == 0x80:
    dec result
    inc back

type RecordLayout = object
  ## What of a record's variable part is stored in a slot.
  labelLen: int
  keepPools: bool
  entries: seq[int] ## indices into the record's `entries`

func layoutOf(record: LeaseRecord): RecordLayout =
  ## Who gets the room, in this order: the machine id and class, which
  ## decide where the charge lands and always fit (`fitsRecord` is checked
  ## before a grant, and the same limit when a record is read); the named pools, all or none, because they are charged too; the
  ## entries, each whole or not at all; and the label, which only a person
  ## reads, gets what is left.
  let version1 = record.recordVersion == 1'u32
  let fixedSize = if version1: RecordFixedSizeV1 else: RecordFixedSizeV2
  var left = SlotSize - fixedSize - record.stringRoomTaken
  var poolBytes = 0
  for pool in record.pools:
    poolBytes += 2 + pool.name.len + 4
  result.keepPools = poolBytes <= left
  if result.keepPools: left -= poolBytes
  if not version1:
    var stored: set[uint16]
    for i, entry in record.entries:
      if entry.kind == 0'u16 or entry.kind in stored or
          entry.bytes.len == 0 or 4 + entry.bytes.len > left:
        continue
      stored.incl(entry.kind)
      result.entries.add(i)
      left -= 4 + entry.bytes.len
  result.labelLen = labelCut(record.label, left)

func entryOf*(record: LeaseRecord; kind: uint16): Option[string] =
  ## The bytes of the record's entry of `kind`, if it has one.
  for entry in record.entries:
    if entry.kind == kind: return some(entry.bytes)

func entriesLeftOut*(record: LeaseRecord): seq[uint16] =
  ## The kinds a write of `record` does not store, for want of room or
  ## because they cannot be stored (kind 0, no bytes, a kind given twice).
  let layout = record.layoutOf
  for i, entry in record.entries:
    if i notin layout.entries: result.add(entry.kind)

proc parseLeaseFile*(buf: string; currentBoot: uint64): LeaseFileLoad =
  ## Judge a lease file's bytes. Pure: no I/O, so every rule is testable
  ## without a daemon.
  ##
  ## THE ORDER IS THE CONTRACT'S. The magic first (anything else is not a
  ## lease file, and is refused rather than overwritten: it may be one whose
  ## magic a newer release changed). Then the boot, from the prefix fixed
  ## for every version: a file of another boot is discarded whatever its
  ## version, because no process it names can still run. Only then the
  ## version, and the records.
  result.verdict = lfvRead
  if buf.len < OffFileSize + 8:
    result.refused("the file is " & $buf.len &
      " bytes, too short to hold a lease file header")
    return
  if buf.getU64(OffMagic) != LeaseFileMagic:
    result.refused("the file does not start with the lease file magic")
    return
  result.foundVersion = buf.getU32(OffVersion)
  if buf.getU64(OffBootId) != currentBoot:
    result.verdict = lfvOtherBoot
    return
  if result.foundVersion == 0'u32 or
      result.foundVersion > LeaseFileFormatVersion:
    result.refused("format version " & $result.foundVersion &
      ", and this runquotad reads versions 1 to " & $LeaseFileFormatVersion)
    return
  result.previousRunId = buf.getU64(OffRunId)
  let headerSize = int(buf.getU32(OffHeaderSize))
  let slotSize = int(buf.getU32(OffSlotSize))
  let slotCount = int(buf.getU32(OffSlotCount))
  if headerSize < OffFileSize + 8 or headerSize > buf.len or
      slotSize < RecordFixedSizeV1 or slotSize > 65536 or
      slotCount > (1 shl 20) or
      headerSize + slotSize * slotCount > buf.len:
    result.refused("its geometry (header " & $headerSize & " bytes, " &
      $slotCount & " slots of " & $slotSize & " bytes) does not fit its " &
      $buf.len & " bytes")
    return
  for i in 0 ..< slotCount:
    let s = headerSize + i * slotSize
    let state = buf.getU32(s + SlotOffState)
    case state
    of SlotFree:
      discard
    of SlotTaken:
      inc result.uncommitted
    of SlotCommitted:
      let version = buf.getU32(s + SlotOffRecordVersion)
      if version == 0'u32 or version > LeaseRecordVersion:
        result.refused("slot " & $i & ": record version " & $version &
          ", and this runquotad reads versions 1 to " & $LeaseRecordVersion)
        return
      var record = LeaseRecord(recordVersion: version)
      var problem = ""
      if not parseRecord(buf, s, slotSize, i, record, problem):
        result.refused(problem)
        return
      result.records.add(record)
    else:
      result.refused("slot " & $i & ": state " & $state &
        ", which no record version defines")
      return

proc loadLeaseFile*(path: string): LeaseFileLoad =
  ## Read the lease file an earlier daemon left at `path`.
  ##
  ## READ WITH `read(2)`, NOT MAPPED. The file is only ever written through
  ## mappings, and a read of a file another process has mapped sees the same
  ## page cache; a copy also means nothing this daemon does later can be
  ## confused with what it found.
  ##
  ## On POSIX the file must be a regular file owned by this process's user:
  ## only the daemon's principal may open it, and the rendezvous directory
  ## it sits in is verified to be the daemon's. Anything else is refused --
  ## it is not this daemon's to overwrite.
  when not leaseFileSupported:
    result.verdict = lfvAbsent
  else:
    when defined(windows):
      if not fileExists(path):
        result.verdict = lfvAbsent
        return
      var buf: string
      try:
        if getFileSize(path) > MaxReadableFileBytes:
          result.refused("the file is larger than " & $MaxReadableFileBytes &
            " bytes")
          return
        buf = readFile(path)
      except CatchableError as error:
        result.refused("it cannot be read: " & error.msg)
        return
      result = parseLeaseFile(buf, bootId())
    else:
      let fd = posix.open(path.cstring, O_RDONLY or O_CLOEXEC or oNoFollow)
      if fd < 0:
        if errno == ENOENT:
          result.verdict = lfvAbsent
        else:
          result.refused("it cannot be opened: " & $strerror(errno))
        return
      defer: discard posix.close(fd)
      var info: Stat
      if fstat(fd, info) != 0:
        result.refused("it cannot be inspected: " & $strerror(errno))
        return
      if not S_ISREG(info.st_mode):
        result.refused("it is not a regular file")
        return
      if info.st_uid != geteuid():
        result.refused("it is owned by uid " & $info.st_uid &
          ", not by this daemon's uid " & $geteuid())
        return
      if info.st_size > MaxReadableFileBytes:
        result.refused("the file is larger than " & $MaxReadableFileBytes &
          " bytes")
        return
      var buf = newString(int(info.st_size))
      var done = 0
      while done < buf.len:
        let got = read(fd, addr buf[done], buf.len - done)
        if got < 0:
          if errno == EINTR: continue
          result.refused("it cannot be read: " & $strerror(errno))
          return
        if got == 0: break
        done += got
      buf.setLen(done)
      result = parseLeaseFile(buf, bootId())

# ---------------------------------------------------------------------------
# The daemon's own file
# ---------------------------------------------------------------------------

when leaseFileSupported:
  type ShmBase = ptr UncheckedArray[byte]

  template at(base: ShmBase; offset: int; T: typedesc): ptr T =
    cast[ptr T](addr base[offset])

  proc storeU32Release(base: ShmBase; off: int; v: uint32) {.inline.} =
    atomicStoreN(at(base, off, uint32), v, ATOMIC_RELEASE)
  proc storeU64Release(base: ShmBase; off: int; v: uint64) {.inline.} =
    atomicStoreN(at(base, off, uint64), v, ATOMIC_RELEASE)
  proc storeU32Relaxed(base: ShmBase; off: int; v: uint32) {.inline.} =
    atomicStoreN(at(base, off, uint32), v, ATOMIC_RELAXED)
  proc storeU64Relaxed(base: ShmBase; off: int; v: uint64) {.inline.} =
    atomicStoreN(at(base, off, uint64), v, ATOMIC_RELAXED)
  proc storeU16(base: ShmBase; off: int; v: uint16) {.inline.} =
    at(base, off, uint16)[] = v

  proc slotStart(slot: int): int {.inline.} = HeaderSize + slot * SlotSize

  proc writeRecordBody(base: ShmBase; slot: int; record: LeaseRecord) =
    ## Every field of a record but its state word, checksum last. Called
    ## while the slot is NOT committed (free or taken), so a reader can never
    ## take a half-written record for a committed one.
    let s = slotStart(slot)
    # Version 1 only when asked for (a compatibility test writing what an
    # older daemon wrote); every other write is the current version.
    let version =
      if record.recordVersion == 1'u32: 1'u32 else: LeaseRecordVersion
    let fixedSize = if version == 1'u32: RecordFixedSizeV1 else: RecordFixedSizeV2
    zeroMem(addr base[s + ChecksumFrom], SlotSize - ChecksumFrom)
    storeU32Relaxed(base, s + SlotOffCharge, record.cpuMilli)
    storeU32Relaxed(base, s + SlotOffRecordVersion, version)
    storeU32Relaxed(base, s + SlotOffFixedSize, uint32(fixedSize))
    storeU64Relaxed(base, s + SlotOffLeaseId, record.leaseId)
    storeU64Relaxed(base, s + SlotOffSessionId, record.sessionId)
    storeU64Relaxed(base, s + SlotOffChildPid, record.childPid)
    storeU64Relaxed(base, s + SlotOffChildStamp, record.childStartStamp)
    storeU64Relaxed(base, s + SlotOffMemory, record.memoryBytes)
    storeU64Relaxed(base, s + SlotOffHardLimit, record.hardMemoryLimit)
    storeU64Relaxed(base, s + SlotOffOwnerId, record.ownerId)
    base[s + SlotOffOwnerKind] = record.ownerKind
    base[s + SlotOffIoClass] = uint8(ord(record.ioClass))
    base[s + SlotOffPurpose] = uint8(ord(record.purpose))
    base[s + SlotOffPriority] = uint8(ord(record.priority))
    storeU32Relaxed(base, s + SlotOffProcessCount, record.processCount)
    if version >= 2'u32:
      storeU64Relaxed(base, s + SlotOffOriginRun, record.originRunId)
      storeU64Relaxed(base, s + SlotOffOriginLease, record.originLeaseId)
      storeU64Relaxed(base, s + SlotOffParentLease, record.parentLeaseId)
    # THE STRING REGION, then the entries, as `layoutOf` shares out the
    # room. What is not stored is said in the flags rather than hidden: a
    # lease reloaded without its pools charges its machine but not them.
    let layout = record.layoutOf
    var flags = record.flags and
      not (FlagLabelTruncated or FlagPoolsDropped or FlagEntries)
    if not layout.keepPools: flags = flags or FlagPoolsDropped
    if layout.entries.len > 0: flags = flags or FlagEntries
    var label = record.label
    if layout.labelLen < label.len:
      label.setLen(layout.labelLen)
      flags = flags or FlagLabelTruncated
    var v = s + fixedSize
    for text in [record.machineId, record.className, label]:
      storeU16(base, v, uint16(text.len))
      v += 2
      if text.len > 0:
        copyMem(addr base[v], unsafeAddr text[0], text.len)
        v += text.len
    if layout.keepPools:
      storeU16(base, v, uint16(record.pools.len))
      v += 2
      for pool in record.pools:
        storeU16(base, v, uint16(pool.name.len))
        v += 2
        if pool.name.len > 0:
          copyMem(addr base[v], unsafeAddr pool.name[0], pool.name.len)
          v += pool.name.len
        at(base, v, uint32)[] = pool.units
        v += 4
    else:
      storeU16(base, v, 0'u16)
      v += 2
    storeU32Relaxed(base, s + SlotOffVarLength,
      uint32(v - (s + fixedSize)))
    for i in layout.entries:
      let entry = record.entries[i]
      storeU16(base, v, entry.kind)
      storeU16(base, v + 2, uint16(entry.bytes.len))
      copyMem(addr base[v + 4], unsafeAddr entry.bytes[0], entry.bytes.len)
      v += 4 + entry.bytes.len
    storeU32Relaxed(base, s + SlotOffFlags, flags)
    storeU64Relaxed(base, s + SlotOffChecksum,
      fnv1a64(base, s + ChecksumFrom, s + SlotSize))

proc subLeaseTreeTops*(records: openArray[LeaseRecord]): HashSet[int] =
  ## The INDICES of the records whose parent link a reload CUTS, making them
  ## host leases: the TOP of each broken subtree. A record's parent is named
  ## by id in the same file; a chain that never reaches a host record
  ## (parent 0) is broken either by a parent that is not in the file -- the
  ## record naming it is the top -- or by a cycle, whose lowest id is the top
  ## (a record that is its own parent is a cycle of one). Every other record
  ## keeps its parent, so what is below a top stays its sub-lease and the
  ## same capacity is charged once.
  ##
  ## A DUPLICATED ID names its first copy: a parent link to it, and the
  ## walk, follow that copy, and every later copy is a top, charged as a
  ## host lease of its own. A reload may then charge too much, never too
  ## little, and no lookup by id can miss.
  ##
  ## ONE PASS, LINEAR in the number of records: each record is visited once,
  ## in a three-state walk (unvisited, on the current path, done). A path
  ## that meets a done record, a host record or a missing parent ends; one
  ## that meets a record on itself has found a cycle. Walking every record's
  ## chain afresh was quadratic: a 4095-record cycle took seconds to load.
  const OnPath = 1'u8
  const Done = 2'u8
  var indexOf = initTable[uint64, int](max(4, records.len * 2))
  for i, record in records:
    if indexOf.hasKey(record.leaseId):
      result.incl(i)
    else:
      indexOf[record.leaseId] = i
  var state = newSeq[uint8](records.len)
  var path: seq[int] = @[]
  for first in 0 ..< records.len:
    if state[first] != 0'u8 or first in result:
      continue
    path.setLen(0)
    var at = first
    while true:
      if state[at] == Done:
        break
      if state[at] == OnPath:
        # A cycle: the members are the path from `at` to its end; the top is
        # the lowest lease id among them.
        var top = at
        var i = path.high
        while path[i] != at:
          if records[path[i]].leaseId < records[top].leaseId:
            top = path[i]
          dec i
        result.incl(top)
        break
      state[at] = OnPath
      path.add(at)
      let parent = records[at].parentLeaseId
      if parent == 0'u64:
        break
      if not indexOf.hasKey(parent):
        result.incl(at)
        break
      at = indexOf[parent]
    for index in path:
      state[index] = Done

proc leaseFileSegmentSize*(slotCount: int): int =
  let raw = HeaderSize + slotCount * SlotSize
  when leaseFileSupported:
    let ps = pageSize()
    ((raw + ps - 1) div ps) * ps
  else:
    raw

proc newRunId*(): uint64 =
  ## A random 64-bit daemon-run identifier, never 0 (0 means "no run").
  ##
  ## From the operating system's random source (`std/sysrand`:
  ## `getrandom`, `getentropy` or `BCryptGenRandom`). Where that fails, a
  ## mix of the time, the pid and an address: weaker, but a run identifier
  ## only has to differ from the previous runs on this endpoint, not resist
  ## an adversary -- the owner check, not the run, keeps one user out of
  ## another's leases.
  var bytes: array[8, byte]
  var ok = false
  try:
    ok = urandom(bytes)
  except CatchableError:
    ok = false
  if ok:
    copyMem(addr result, addr bytes[0], 8)
  if result == 0'u64:
    var mix = 1469598103934665603'u64
    when leaseFileSupported:
      for part in [uint64(epochTime() * 1e9), uint64(getCurrentProcessId()),
                   cast[uint64](addr bytes)]:
        mix = (mix xor part) * 1099511628211'u64
    result = mix or 1'u64

proc rebuildFreeList(file: var LeaseFile; used: int) =
  file.freeSlots.setLen(0)
  for slot in countdown(file.slotCount - 1, used):
    file.freeSlots.add(int32(slot))
  file.slotsUsed = used

proc createLeaseFile*(path: string; runId: uint64;
                      records: openArray[LeaseRecord];
                      slotCount = DefaultLeaseSlots;
                      mode = 0o600): LeaseFile =
  ## Create this daemon's lease file at `path`, holding `records` committed
  ## in slots `0 ..< records.len` (in that order), and map it for writing.
  ## Never raises: on failure the file is `lfsUnavailable` with the reason,
  ## and nothing is left at `path` that was not there before.
  ##
  ## PUBLISH-BEFORE-WRITE: the file is built under a unique temporary name,
  ## every field and record written, the magic release-stored LAST, and only
  ## then renamed over `path`. The rename replaces the previous daemon's
  ## file in one step: a crash before it leaves that file, which the next
  ## daemon reads again, and never a half-built one.
  ##
  ## `mode` 0600: nothing but the daemon reads the file (no client maps it),
  ## and only the daemon's principal may open it.
  result.path = path
  result.runId = runId
  result.state = lfsUnavailable
  if path.len == 0:
    result.state = lfsOff
    return
  if records.len > slotCount:
    result.reason = $records.len & " recorded leases do not fit " &
      $slotCount & " slots"
    return
  when not leaseFileSupported:
    result.state = lfsOff
  else:
    let size = leaseFileSegmentSize(slotCount)
    let uniq = int(epochTime() * 1_000_000) mod 1_000_000
    let tmp = path & ".tmp." & $getCurrentProcessId() & "." & $uniq
    template initialise(base: ShmBase) =
      storeU32Relaxed(base, OffVersion, LeaseFileFormatVersion)
      storeU32Relaxed(base, OffHeaderSize, uint32(HeaderSize))
      storeU64Relaxed(base, OffBootId, bootId())
      storeU64Relaxed(base, OffRunId, runId)
      let pid = getCurrentProcessId()
      storeU64Relaxed(base, OffOwnerPid, uint64(pid))
      storeU64Relaxed(base, OffOwnerStart, processStartTime(pid))
      storeU32Relaxed(base, OffSlotSize, uint32(SlotSize))
      storeU32Relaxed(base, OffSlotCount, uint32(slotCount))
      storeU64Relaxed(base, OffFileSize, uint64(size))
      for i, record in records:
        writeRecordBody(base, i, record)
        storeU32Release(base, slotStart(i) + SlotOffState, SlotCommitted)
      storeU64Release(base, OffMagic, LeaseFileMagic)
    when defined(windows):
      # THE MODE IS PART OF THE CREATE, as for the published table: a file
      # created under the directory's inherited DACL would have a window in
      # which another account could open it. Exclusive (share mode 0) until
      # it is renamed into place.
      var security: SegmentSecurity
      initSegmentSecurity(security, mode)
      if not security.ok:
        result.reason = "cannot build the security descriptor for " & tmp
        return
      let tfile = createFileW(newWideCString(tmp),
        GENERIC_READ or GENERIC_WRITE, 0, addr security.attributes,
        CREATE_NEW, FILE_ATTRIBUTE_NORMAL, Handle(0))
      if tfile == INVALID_HANDLE_VALUE:
        result.reason = "cannot create " & tmp & ": " &
          osErrorMsg(osLastError())
        return
      var sizeHigh = LONG(uint64(size) shr 32)
      let sized =
        setFilePointer(tfile, LONG(uint64(size) and 0xFFFF_FFFF'u64),
          addr sizeHigh, FILE_BEGIN) != DWORD(INVALID_SET_FILE_POINTER) and
        setEndOfFile(tfile) != 0
      if not sized:
        result.reason = "cannot size " & tmp & ": " & osErrorMsg(osLastError())
        discard closeHandle(tfile)
        discard deleteFileW(newWideCString(tmp))
        return
      let tmapping = createFileMappingW(tfile, nil, PAGE_READWRITE, 0, 0, nil)
      if tmapping == Handle(0):
        result.reason = "cannot map " & tmp & ": " & osErrorMsg(osLastError())
        discard closeHandle(tfile)
        discard deleteFileW(newWideCString(tmp))
        return
      let p = mapViewOfFileEx(tmapping, FILE_MAP_WRITE, 0, 0, WinSizeT(size),
        nil)
      discard closeHandle(tmapping)
      if p == nil:
        result.reason = "cannot map " & tmp & ": " & osErrorMsg(osLastError())
        discard closeHandle(tfile)
        discard deleteFileW(newWideCString(tmp))
        return
      initialise(cast[ShmBase](p))
      discard unmapViewOfFile(p)
      discard closeHandle(tfile)
      # REPLACE-EXISTING. The previous daemon's file is mapped by nobody once
      # that daemon has exited; one that is still exiting (a retirement) may
      # hold it for a moment, so the rename is retried briefly before the
      # file is reported unavailable.
      var moved = false
      for _ in 0 ..< 50:
        if moveFileExW(newWideCString(tmp), newWideCString(path),
            MOVEFILE_REPLACE_EXISTING) != 0:
          moved = true
          break
        sleep(100)
      if not moved:
        result.reason = "cannot rename " & tmp & " to " & path & ": " &
          osErrorMsg(osLastError())
        discard deleteFileW(newWideCString(tmp))
        return
      let file = createFileW(newWideCString(path),
        GENERIC_READ or GENERIC_WRITE, FILE_SHARE_READ or FILE_SHARE_DELETE,
        nil, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, Handle(0))
      if file == INVALID_HANDLE_VALUE:
        result.reason = "cannot reopen " & path & ": " &
          osErrorMsg(osLastError())
        return
      let mapping = createFileMappingW(file, nil, PAGE_READWRITE, 0, 0, nil)
      discard closeHandle(file)
      if mapping == Handle(0):
        result.reason = "cannot map " & path & ": " & osErrorMsg(osLastError())
        return
      let mapped = mapViewOfFileEx(mapping, FILE_MAP_WRITE, 0, 0,
        WinSizeT(size), nil)
      discard closeHandle(mapping)
      if mapped == nil:
        result.reason = "cannot map " & path & ": " & osErrorMsg(osLastError())
        return
      result.base = cast[ShmBase](mapped)
    else:
      result.fd = -1
      discard unlink(tmp.cstring)
      let fd = posix.open(tmp.cstring, O_RDWR or O_CREAT or O_EXCL or
        O_CLOEXEC, Mode(mode))
      if fd < 0:
        result.reason = "cannot create " & tmp & ": " & $strerror(errno)
        return
      template giveUp(step: string; code: cint) =
        let why = step & " " & tmp & ": " & $strerror(code)
        discard posix.close(fd)
        discard unlink(tmp.cstring)
        result.reason = why
        return
      # `open` honours the umask; the mode is set explicitly.
      if fchmod(fd, Mode(mode)) != 0:
        giveUp("cannot set the mode of", errno)
      if ftruncate(fd, Off(size)) != 0:
        giveUp("cannot size", errno)
      # BACKING BEFORE MAPPING: a store into a sparse page that the file
      # system cannot back is a SIGBUS, not an errno.
      let allocated = allocateBacking(fd, size)
      if allocated != 0:
        giveUp("cannot allocate " & $size & " bytes for", allocated)
      let p = mmap(nil, size, PROT_READ or PROT_WRITE, MAP_SHARED, fd, 0)
      if p == MAP_FAILED:
        giveUp("cannot map", errno)
      initialise(cast[ShmBase](p))
      if cRename(tmp.cstring, path.cstring) != 0:
        let code = errno
        discard munmap(p, size)
        giveUp("cannot rename it to " & path & ":", code)
      # FROM HERE THE FILE IS THE ONE AT `path`; the mapping and the
      # descriptor follow the inode through the rename.
      result.base = cast[ShmBase](p)
      result.fd = fd
    result.size = size
    result.slotCount = slotCount
    result.rebuildFreeList(records.len)
    result.state = lfsOpen

proc refusedLeaseFile*(path: string; runId: uint64;
                       load: LeaseFileLoad): LeaseFile =
  ## The handle of a daemon that found a file it cannot read: nothing is
  ## mapped, the file is left exactly as found, and no grant is made.
  LeaseFile(path: path, runId: runId, state: lfsRefused, reason: load.reason,
    foundVersion: load.foundVersion)

proc recording*(file: LeaseFile): bool {.inline.} =
  file.state == lfsOpen

proc refusesGrants*(file: LeaseFile): bool {.inline.} =
  ## Whether no grant may be made: the file found cannot be read
  ## (`lfsRefused`), or this daemon's own file cannot be created or mapped
  ## (`lfsUnavailable`). A grant the daemon cannot record before it answers
  ## is a lease the next daemon would not charge, so it is not made.
  file.state in {lfsRefused, lfsUnavailable}

const SpareSlots* = 1
  ## Slots a grant may not take. A record whose child changes while it is
  ## committed (a VM restarted in place names a new process) is written to
  ## a FRESH slot and committed there before the old one is freed, so the
  ## running process is recorded at every instant; the spare guarantees that
  ## slot exists even when grants have filled the file.

proc hasFreeSlot*(file: LeaseFile): bool {.inline.} =
  ## Whether a grant may be recorded now. A file that records nothing (an
  ## in-process daemon) never holds a grant back for want of a slot.
  file.state != lfsOpen or file.freeSlots.len > SpareSlots

proc takeSlot*(file: var LeaseFile; leaseId: uint64;
               spare = false): int =
  ## Take a slot, mark it taken, and answer its index, or -1 when the file
  ## records nothing or has none to give. A grant (`spare = false`) leaves
  ## `SpareSlots` free; moving a committed record (`spare = true`) may take
  ## them.
  when leaseFileSupported:
    let reserve = if spare: 0 else: SpareSlots
    if file.state != lfsOpen or file.freeSlots.len <= reserve:
      return -1
    result = int(file.freeSlots.pop())
    inc file.slotsUsed
    let s = slotStart(result)
    storeU64Relaxed(file.base, s + SlotOffLeaseId, leaseId)
    storeU32Release(file.base, s + SlotOffState, SlotTaken)
  else:
    -1

proc commitSlot*(file: var LeaseFile; slot: int; record: LeaseRecord) =
  ## Record a lease's child in its slot: every field, then the committed
  ## mark with release ordering. The caller answers `LeaseRunning` only
  ## after this returns. Callers commit a slot ONCE: a committed record
  ## whose child changes is written to a new slot (`SpareSlots`). Should a
  ## committed slot be written again anyway, it is first taken back to
  ## "taken", so a reader never sees a mix of two identities.
  when leaseFileSupported:
    if file.state != lfsOpen or slot < 0 or slot >= file.slotCount:
      return
    let s = slotStart(slot)
    storeU32Release(file.base, s + SlotOffState, SlotTaken)
    writeRecordBody(file.base, slot, record)
    storeU32Release(file.base, s + SlotOffState, SlotCommitted)

proc setSlotCharge*(file: var LeaseFile; slot: int; cpuMilli: uint32) =
  ## A resized lease's new CPU charge: one atomic store, outside the
  ## checksum, so a crash cannot leave the record invalid.
  when leaseFileSupported:
    if file.state != lfsOpen or slot < 0 or slot >= file.slotCount:
      return
    storeU32Release(file.base, slotStart(slot) + SlotOffCharge, cpuMilli)

proc freeSlot*(file: var LeaseFile; slot: int) =
  ## The lease is released, finished or resolved: its slot is free again.
  when leaseFileSupported:
    if file.state != lfsOpen or slot < 0 or slot >= file.slotCount:
      return
    # A SLOT ALREADY FREE IS NOT FREED AGAIN: listed twice, it would be
    # handed to two leases, and the second commit would overwrite the
    # first one's child. Only this daemon writes the state word.
    if atomicLoadN(at(file.base, slotStart(slot) + SlotOffState, uint32),
        ATOMIC_RELAXED) == SlotFree:
      return
    storeU32Release(file.base, slotStart(slot) + SlotOffState, SlotFree)
    file.freeSlots.add(int32(slot))
    if file.slotsUsed > 0:
      dec file.slotsUsed

proc close*(file: var LeaseFile) =
  ## Unmap the file and stop recording. The FILE stays: it is what the next
  ## daemon reads. Writes after this are no-ops.
  when leaseFileSupported:
    if file.state == lfsOpen and file.base != nil:
      when defined(windows):
        discard unmapViewOfFile(cast[pointer](file.base))
      else:
        discard munmap(cast[pointer](file.base), file.size)
        if file.fd >= 0:
          discard posix.close(file.fd)
        file.fd = -1
      file.base = nil
  if file.state == lfsOpen:
    file.state = lfsOff
    file.reason = "closed"

proc fileIsGone*(file: LeaseFile): bool =
  ## Whether the refused file has been removed (the administrator's
  ## resolution): asked on each admission decision while grants are refused.
  file.path.len > 0 and not fileExists(file.path)

proc runIdText*(runId: uint64): string =
  ## The spelling of a run identifier in diagnostics and inspection: 16
  ## lower-case hex digits, as `RUNQUOTA_PARENT_LEASE` spells it.
  toHex(runId, 16).toLowerAscii()
