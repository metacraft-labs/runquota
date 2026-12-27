## The lease file module (`runquota_persistence/crash_recovery`) on its own:
## what a daemon writes is what the next one reads, and every rule that
## makes a file unreadable refuses it rather than skipping what it cannot
## read (the user book's "Running leases across a restart").
##
## The daemon's behaviour over a real restart is
## `tests/integration/t_restarted_daemon_charges_running_leases` and its
## siblings; this file pins the module's own contract, case by case, on a
## real file in a scratch directory. NO MOCKS.

import std/[monotimes, options, os, sets, strutils, tempfiles, times, unittest]
from std/unicode import validateUtf8

import runquota_core/types
import runquota_persistence/crash_recovery
from shm_lease/anchor import bootId

proc sampleRecord(id: uint64; pid = 4242'u64): LeaseRecord =
  LeaseRecord(leaseId: id, sessionId: 3, childPid: pid, childStartStamp: 99,
    cpuMilli: 2500, memoryBytes: 1'u64 shl 30, hardMemoryLimit: 0,
    ownerId: 1000, ownerKind: 2, ioClass: ioHeavy,
    purpose: leasePurposeBenchmark, priority: priorityBackground,
    processCount: 3, machineId: "local", className: "ci", label: "cc foo.c",
    pools: @[PoolCharge(name: "linker", units: 2)])

proc patchU32(path: string; offset: int; value: uint32) =
  var bytes = readFile(path)
  copyMem(addr bytes[offset], unsafeAddr value, 4)
  writeFile(path, bytes)

proc patchU64(path: string; offset: int; value: uint64) =
  var bytes = readFile(path)
  copyMem(addr bytes[offset], unsafeAddr value, 8)
  writeFile(path, bytes)

proc u16(value: int): string =
  result = newString(2)
  let v = uint16(value)
  copyMem(addr result[0], unsafeAddr v, 2)

proc listed(kind: int; bytes: string): string =
  ## One entry as it is on disk.
  u16(kind) & u16(bytes.len) & bytes

proc variableEnd(bytes: string; slot = 0): int =
  ## Where the slot's strings end, and its entries therefore start.
  let s = HeaderSize + slot * SlotSize
  var fixed, strings: uint32
  copyMem(addr fixed, unsafeAddr bytes[s + 20], 4)
  copyMem(addr strings, unsafeAddr bytes[s + 88], 4)
  s + int(fixed) + int(strings)

proc rewriteEntries(path: string; list: string; flags: uint32) =
  ## Slot 0 with `list` in place of whatever followed its strings, the given
  ## flags, and a checksum that covers both: what a writer with a defect, or
  ## one of another release, could leave behind.
  var bytes = readFile(path)
  let at = bytes.variableEnd
  let slotEnd = HeaderSize + SlotSize
  doAssert at + list.len <= slotEnd
  for i in at ..< slotEnd: bytes[i] = '\0'
  for i, c in list: bytes[at + i] = c
  copyMem(addr bytes[HeaderSize + 92], unsafeAddr flags, 4)
  var sum = 14695981039346656037'u64
  for i in HeaderSize + 16 ..< slotEnd:
    sum = (sum xor uint64(ord(bytes[i]))) * 1099511628211'u64
  copyMem(addr bytes[HeaderSize + 8], unsafeAddr sum, 8)
  writeFile(path, bytes)

when leaseFileSupported:
  suite "the lease file":
    var dir: string
    setup:
      dir = createTempDir("rqlf", "")
    teardown:
      removeDir(dir)

    test "no file reads as nothing to charge":
      check loadLeaseFile(dir / "leases").verdict == lfvAbsent

    test "a committed record reads back exactly; a taken slot is released":
      let path = dir / "leases"
      var file = createLeaseFile(path, 0x1234'u64, [], slotCount = 8)
      check file.state == lfsOpen
      check file.slotCount == 8 and file.slotsUsed == 0
      let committed = file.takeSlot(1)
      let taken = file.takeSlot(2)
      check committed >= 0 and taken >= 0 and committed != taken
      file.commitSlot(committed, sampleRecord(1))
      file.setSlotCharge(committed, 4000)
      check file.slotsUsed == 2
      let load = loadLeaseFile(path)
      check load.verdict == lfvRead
      check load.foundVersion == LeaseFileFormatVersion
      check load.previousRunId == 0x1234'u64
      check load.uncommitted == 1
      check load.records.len == 1
      let record = load.records[0]
      var want = sampleRecord(1)
      want.cpuMilli = 4000
      want.recordVersion = LeaseRecordVersion
      check record == want
      file.close()

    test "a freed slot is free again, and a file built from records holds them":
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [sampleRecord(5), sampleRecord(6)],
        slotCount = 2)
      check file.slotsUsed == 2
      check not file.hasFreeSlot
      check file.takeSlot(9) == -1
      file.freeSlot(0)
      # One free slot is the spare: no grant may take it, a moved record may.
      check not file.hasFreeSlot
      check file.takeSlot(9) == -1
      check file.takeSlot(9, spare = true) == 0
      file.close()
      let load = loadLeaseFile(path)
      check load.records.len == 1
      check load.records[0].leaseId == 6
      check load.uncommitted == 1

    test "a recommitted slot (a VM restarted in place) holds the new child":
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [], slotCount = 4)
      let slot = file.takeSlot(1)
      file.commitSlot(slot, sampleRecord(1, pid = 10))
      file.commitSlot(slot, sampleRecord(1, pid = 20))
      file.close()
      let load = loadLeaseFile(path)
      check load.records.len == 1 and load.records[0].childPid == 20

    test "a long label is shortened; pools that cannot fit are dropped":
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [], slotCount = 4)
      var record = sampleRecord(1)
      record.label = repeat('x', 2000)
      let slot = file.takeSlot(1)
      file.commitSlot(slot, record)
      var pooled = sampleRecord(2)
      pooled.label = ""
      for i in 0 ..< 100:
        pooled.pools.add(PoolCharge(name: "pool-number-" & $i, units: 1))
      let second = file.takeSlot(2)
      file.commitSlot(second, pooled)
      file.close()
      let load = loadLeaseFile(path)
      check load.verdict == lfvRead
      check load.records.len == 2
      for got in load.records:
        if got.leaseId == 1:
          check (got.flags and FlagLabelTruncated) != 0
          check got.label.len < 2000 and got.pools.len == 1
        else:
          check (got.flags and FlagPoolsDropped) != 0
          check got.pools.len == 0
          check got.machineId == "local" and got.className == "ci"

    test "a record's entries read back, of kinds this build does not know too":
      let path = dir / "leases"
      var record = sampleRecord(1)
      record.entries = @[LeaseEntry(kind: 40000, bytes: "\0unknown\xFF"),
        LeaseEntry(kind: 7, bytes: "x")]
      var file = createLeaseFile(path, 7, [record, sampleRecord(2)],
        slotCount = 4)
      file.setSlotCharge(0, 4000)
      file.close()
      let load = loadLeaseFile(path)
      check load.verdict == lfvRead
      check load.records.len == 2
      var want = record
      want.cpuMilli = 4000
      want.recordVersion = LeaseRecordVersion
      want.flags = FlagEntries
      check load.records[0] == want
      check load.records[0].entryOf(7) == some("x")
      check load.records[0].entryOf(8).isNone
      # The record beside it has none, and does not say it has.
      check load.records[1].entries.len == 0
      check load.records[1].flags == 0'u32
      check load.records[1].entryProblem == ""
      # ON DISK: directly behind the strings and not counted in their length,
      # which is what lets a release that does not know entries read the
      # record.
      let bytes = readFile(path)
      let at = bytes.variableEnd
      let list = listed(40000, "\0unknown\xFF") & listed(7, "x")
      check bytes[at ..< at + list.len] == list
      check bytes[at + list.len ..< at + list.len + 2] == "\0\0"

    test "the label gives way to an entry; one that does not fit is left out whole":
      let path = dir / "leases"
      var record = sampleRecord(1)
      record.label = repeat('l', 5000)
      record.entries = @[
        LeaseEntry(kind: 1, bytes: repeat('a', SlotSize)),
        LeaseEntry(kind: 2, bytes: repeat('b', 600)),
        LeaseEntry(kind: 3, bytes: repeat('c', 600)),
        LeaseEntry(kind: 4, bytes: "d")]
      check record.entriesLeftOut == @[1'u16, 3'u16]
      var file = createLeaseFile(path, 7, [record], slotCount = 2)
      file.close()
      let got = loadLeaseFile(path).records[0]
      check got.entries == @[record.entries[1], record.entries[3]]
      check got.entryProblem == ""
      check got.pools == record.pools
      check got.flags == (FlagLabelTruncated or FlagEntries)
      # Not a byte is wasted: the slot is full, and its end ends the list.
      check got.label.len > 0
      check readFile(path).variableEnd + 4 + 600 + 4 + 1 ==
        HeaderSize + SlotSize

    test "named pools are charged, so they are kept before entries":
      let path = dir / "leases"
      var record = sampleRecord(1)
      record.pools = @[]
      for i in 10 ..< 50:
        record.pools.add(PoolCharge(name: "pool-number-" & $i, units: 1))
      record.entries = @[LeaseEntry(kind: 1, bytes: repeat('a', 78))]
      check record.entriesLeftOut == @[1'u16]
      var file = createLeaseFile(path, 7, [record], slotCount = 2)
      file.close()
      let got = loadLeaseFile(path).records[0]
      check got.pools == record.pools
      check got.entries.len == 0
      check (got.flags and (FlagEntries or FlagPoolsDropped)) == 0

    test "what cannot be an entry is not written, nor a flag without a list":
      let path = dir / "leases"
      var record = sampleRecord(1)
      # As a daemon that reloads a record and lost its entries hands it on.
      record.flags = FlagEntries
      record.entries = @[LeaseEntry(kind: 0, bytes: "zero"),
        LeaseEntry(kind: 5, bytes: "")]
      check record.entriesLeftOut == @[0'u16, 5'u16]
      var twice = sampleRecord(2)
      twice.entries = @[LeaseEntry(kind: 5, bytes: "first"),
        LeaseEntry(kind: 5, bytes: "second")]
      check twice.entriesLeftOut == @[5'u16]
      var old = sampleRecord(3)
      old.recordVersion = 1
      old.entries = @[LeaseEntry(kind: 5, bytes: "first")]
      check old.entriesLeftOut == @[5'u16]
      var file = createLeaseFile(path, 7, [record, twice, old], slotCount = 4)
      file.close()
      let load = loadLeaseFile(path)
      check load.verdict == lfvRead
      check load.records.len == 3
      check load.records[0].entries.len == 0 and load.records[0].flags == 0
      check load.records[1].entries == @[twice.entries[0]]
      check load.records[2].entries.len == 0 and load.records[2].flags == 0
      for got in load.records: check got.entryProblem == ""

    test "a list that cannot be right is not used, and the lease still counts":
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [sampleRecord(1)], slotCount = 2)
      file.close()
      let room = HeaderSize + SlotSize - readFile(path).variableEnd
      let good = listed(9, "good")
      for (name, list, problem) in [
          ("no length", good & u16(4) & u16(0), "kind 4 has no valid length"),
          ("past the slot", good & u16(4) & u16(room), "kind 4 has no valid"),
          ("one byte past the slot", u16(4) & u16(room - 3) &
            repeat('x', room - 4), "kind 4 has no valid length"),
          ("cut before its length", listed(9, repeat('x', room - 6)) & u16(4),
            "kind 4 has no valid length"),
          ("a kind twice", good & listed(4, "a") & good,
            "kind 9 is there twice"),
          ("none at all", "", "holds none")]:
        checkpoint name
        path.rewriteEntries(list, FlagEntries)
        let load = loadLeaseFile(path)
        check load.verdict == lfvRead
        check load.records.len == 1
        if load.records.len == 1:
          var got = load.records[0]
          check got.entries.len == 0
          check problem in got.entryProblem
          got.entryProblem = ""
          var want = sampleRecord(1)
          want.recordVersion = LeaseRecordVersion
          want.flags = FlagEntries
          check got == want
      # CONTROLS. The longest entry the slot holds is read, so the case one
      # byte longer fails for its length; without the flag the same bytes
      # are nobody's and are not looked at; and the checksum covers them.
      path.rewriteEntries(listed(4, repeat('x', room - 4)), FlagEntries)
      check loadLeaseFile(path).records[0].entryOf(4) ==
        some(repeat('x', room - 4))
      path.rewriteEntries(good & u16(4) & u16(0), 0)
      check loadLeaseFile(path).records[0].entryProblem == ""
      check loadLeaseFile(path).records[0].entries.len == 0
      path.rewriteEntries(good, FlagEntries)
      var bytes = readFile(path)
      bytes[bytes.variableEnd + 5] = 'X'
      writeFile(path, bytes)
      check "checksum" in loadLeaseFile(path).reason

    test "a machine id must fit the slots of the releases before entries":
      # Such a release started on this file copies the record into 512 bytes.
      var record = sampleRecord(1)
      record.className = ""
      record.machineId = repeat('m', 512 - 128 - 8)
      check record.fitsRecord
      record.machineId.add('m')
      check not record.fitsRecord

    test "a long label is cut at a character boundary, never inside one":
      # The room a label has in this record, from an ASCII label that is cut
      # wherever the room ends.
      let probePath = dir / "probe"
      var probe = createLeaseFile(probePath, 7, [], slotCount = 4)
      var ascii = sampleRecord(1)
      ascii.label = repeat('x', 5000)
      probe.commitSlot(probe.takeSlot(1), ascii)
      probe.close()
      let room = loadLeaseFile(probePath).records[0].label.len
      check room > 4 and room < 5000
      # A four-byte character that starts 0, 1, 2 or 3 bytes before the
      # limit, or that ends exactly at it.
      const clef = "\xF0\x9D\x84\x9E"
      for before in 0 .. 4:
        let path = dir / ("leases-" & $before)
        var file = createLeaseFile(path, 7, [], slotCount = 4)
        var record = sampleRecord(1)
        record.label = repeat('x', room - before) & clef & "tail"
        file.commitSlot(file.takeSlot(1), record)
        file.close()
        let load = loadLeaseFile(path)
        check load.verdict == lfvRead and load.records.len == 1
        let got = load.records[0]
        checkpoint "the character starts " & $before & " bytes before the limit"
        check (got.flags and FlagLabelTruncated) != 0
        if before == 4:
          check got.label == repeat('x', room - 4) & clef
        else:
          check got.label == repeat('x', room - before)
        check validateUtf8(got.label) < 0

    test "a label that gives way to an entry is cut at a character boundary too":
      # `layoutOf` is the one place the label's length is decided, for the
      # slot's room and for an entry's alike.
      let entry = LeaseEntry(kind: 2, bytes: repeat('b', 301))
      let probePath = dir / "probe"
      var ascii = sampleRecord(1)
      ascii.label = repeat('x', 5000)
      ascii.entries = @[entry]
      var probe = createLeaseFile(probePath, 7, [ascii], slotCount = 2)
      probe.close()
      let room = loadLeaseFile(probePath).records[0].label.len
      check room > 4
      for before in 1 .. 3:
        let path = dir / ("entry-" & $before)
        var record = sampleRecord(1)
        record.label = repeat('x', room - before) & "\xF0\x9D\x84\x9E"
        record.entries = @[entry]
        var file = createLeaseFile(path, 7, [record], slotCount = 2)
        file.close()
        let got = loadLeaseFile(path).records[0]
        checkpoint "the character starts " & $before & " bytes before the limit"
        check got.entries == @[entry]
        check got.flags == (FlagLabelTruncated or FlagEntries)
        check got.label == repeat('x', room - before)

    test "labelCut steps back over at most three continuation bytes":
      check labelCut("ab\xE2\x82\xAC", 5) == 5
      check labelCut("ab\xE2\x82\xAC", 4) == 2
      check labelCut("ab\xE2\x82\xAC", 3) == 2
      check labelCut("ab\xE2\x82\xAC", 2) == 2
      check labelCut("abc", 10) == 3
      check labelCut("\xE2\x82\xAC", 0) == 0
      check labelCut("abc", -5) == 0
      # Not UTF-8 at all: the cut moves back no more than a character's tail.
      check labelCut("a" & repeat('\x80', 6), 5) == 2

    test "a file of another boot is discarded whatever its version":
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [sampleRecord(1)], slotCount = 2)
      file.close()
      patchU64(path, 16, bootId() xor 0xFF'u64)
      patchU32(path, 8, LeaseFileFormatVersion + 5)
      check loadLeaseFile(path).verdict == lfvOtherBoot

    test "a newer format version, or record version, is refused and named":
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [sampleRecord(1)], slotCount = 2)
      file.close()
      patchU32(path, 8, LeaseFileFormatVersion + 1)
      let load = loadLeaseFile(path)
      check load.verdict == lfvRefused
      check load.foundVersion == LeaseFileFormatVersion + 1
      check "format version " & $(LeaseFileFormatVersion + 1) in load.reason
      check load.records.len == 0
      patchU32(path, 8, LeaseFileFormatVersion)
      patchU32(path, HeaderSize + 16, LeaseRecordVersion + 1)
      let recordLoad = loadLeaseFile(path)
      check recordLoad.verdict == lfvRefused
      check "slot 0: record version" in recordLoad.reason

    test "a record that fails validation is refused, never skipped":
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [sampleRecord(1)], slotCount = 2)
      file.close()
      let good = readFile(path)
      # A byte of the label changed after the checksum.
      var bytes = good
      let at = HeaderSize + RecordFixedSizeV2 + 2 + "local".len + 2 + "ci".len +
        2
      bytes[at] = char(ord(bytes[at]) xor 1)
      writeFile(path, bytes)
      check loadLeaseFile(path).verdict == lfvRefused
      check "checksum" in loadLeaseFile(path).reason
      # A state no version defines.
      writeFile(path, good)
      patchU32(path, HeaderSize, 7)
      check loadLeaseFile(path).verdict == lfvRefused
      # Not a lease file at all.
      writeFile(path, "hello")
      check loadLeaseFile(path).verdict == lfvRefused
      writeFile(path, repeat('\0', 4096))
      check loadLeaseFile(path).verdict == lfvRefused
      # A geometry that does not fit the file.
      writeFile(path, good)
      patchU32(path, 52, 1'u32 shl 19)
      check "geometry" in loadLeaseFile(path).reason

    test "grants leave the spare slot free":
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [], slotCount = 3)
      check file.takeSlot(1) >= 0
      check file.takeSlot(2) >= 0
      check not file.hasFreeSlot
      check file.takeSlot(3) == -1
      check file.takeSlot(3, spare = true) >= 0
      file.close()

    test "a slot freed twice is handed out once":
      # Listed twice in the free list, one slot would go to two leases and
      # the second commit would overwrite the first one's child.
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [], slotCount = 4)
      let slot = file.takeSlot(1)
      check slot >= 0
      file.freeSlot(slot)
      file.freeSlot(slot)
      check file.slotsUsed == 0
      var handed: seq[int] = @[]
      for id in 2'u64 .. 5'u64:
        let taken = file.takeSlot(id, spare = true)
        if taken >= 0: handed.add(taken)
      check handed.len == 4
      for i in 0 ..< handed.len:
        for j in i + 1 ..< handed.len:
          check handed[i] != handed[j]
      file.close()

    test "the charge is outside the checksum, so a resize keeps it valid":
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [sampleRecord(1)], slotCount = 2)
      for charge in [1000'u32, 9000'u32, 3000'u32]:
        file.setSlotCharge(0, charge)
        let load = loadLeaseFile(path)
        check load.verdict == lfvRead
        check load.records[0].cpuMilli == charge
      file.close()

    test "a record carries its origin and its parent's id":
      # Record version 2: the run and lease id the lease was GRANTED under
      # (what a `RUNQUOTA_PARENT_LEASE` naming it carries, kept across every
      # restart), and for a sub-lease its parent's id in the same file.
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [], slotCount = 4)
      var record = sampleRecord(4)
      record.originRunId = 0xABCDEF'u64
      record.originLeaseId = 41
      record.parentLeaseId = 3
      let slot = file.takeSlot(4)
      file.commitSlot(slot, record)
      file.close()
      let load = loadLeaseFile(path)
      check load.verdict == lfvRead
      check load.records.len == 1
      let got = load.records[0]
      check got.recordVersion == LeaseRecordVersion
      check LeaseRecordVersion >= 2'u32
      check got.originRunId == 0xABCDEF'u64
      check got.originLeaseId == 41'u64
      check got.parentLeaseId == 3'u64
      check got.label == record.label and got.pools == record.pools

    test "a version-1 record, written before origins, still reads":
      # A file an older daemon left: the record has no origin and no parent,
      # which the daemon reloads as before (a host lease whose origin is the
      # previous run and the record's id).
      let path = dir / "leases"
      var file = createLeaseFile(path, 7, [], slotCount = 4)
      var old = sampleRecord(9)
      old.originRunId = 0xFFFF'u64 # not written in version 1
      old.parentLeaseId = 2 # not written in version 1
      old.recordVersion = 1
      let slot = file.takeSlot(9)
      file.commitSlot(slot, old)
      file.close()
      let load = loadLeaseFile(path)
      check load.verdict == lfvRead
      check load.records.len == 1
      let got = load.records[0]
      check got.recordVersion == 1'u32
      check got.originRunId == 0'u64
      check got.originLeaseId == 0'u64
      check got.parentLeaseId == 0'u64
      var want = sampleRecord(9)
      want.recordVersion = 1
      check got == want

    test "a broken lease tree is cut at its top, in one linear pass":
      # `subLeaseTreeTops`: the indices of the records whose parent link the
      # next daemon cuts, making them host leases -- the one whose parent is
      # missing, the lowest id of each cycle (a self-parent is a cycle of
      # one), and every copy of a duplicated id after the first. Everything
      # else keeps its parent.
      proc rec(id, parent: uint64): LeaseRecord =
        LeaseRecord(leaseId: id, parentLeaseId: parent)
      check subLeaseTreeTops([rec(1, 0), rec(2, 1), rec(3, 2)]).len == 0
      check subLeaseTreeTops([rec(7, 7)]) == toHashSet([0])
      check subLeaseTreeTops([rec(11, 99), rec(12, 11), rec(13, 12)]) ==
        toHashSet([0])
      check subLeaseTreeTops([rec(5, 6), rec(6, 4), rec(4, 5), rec(8, 4)]) ==
        toHashSet([2])
      # DUPLICATE IDS: every copy after the first is a top, so each is
      # charged as a host lease of its own (a reload may charge too much,
      # never too little) and no lookup by id can miss.
      check subLeaseTreeTops([rec(5, 99), rec(5, 0)]) == toHashSet([0, 1])
      check subLeaseTreeTops([rec(5, 5), rec(5, 0)]) == toHashSet([0, 1])
      check subLeaseTreeTops([rec(1, 0), rec(2, 1), rec(2, 1)]) ==
        toHashSet([2])
      # A file the size of the default one, all of it a single cycle: the
      # walk is memoized, so this takes milliseconds. (Walking each
      # record's chain afresh took seconds: n^2 steps.)
      var cycle: seq[LeaseRecord] = @[]
      for id in 1'u64 .. 4095'u64:
        cycle.add rec(id, (id mod 4095'u64) + 1'u64)
      let started = getMonoTime()
      let tops = subLeaseTreeTops(cycle)
      let elapsed = getMonoTime() - started
      echo "4095-record cycle: ", elapsed.inMicroseconds, " us"
      check tops == toHashSet([0])
      check elapsed < initDuration(milliseconds = 250)

    test "a run identifier is never 0, and two runs differ":
      let a = newRunId()
      let b = newRunId()
      check a != 0'u64 and b != 0'u64 and a != b
      check runIdText(0xab'u64) == "00000000000000ab"

    test "the file is created owner-only":
      when defined(posix):
        let path = dir / "leases"
        var file = createLeaseFile(path, 7, [], slotCount = 2)
        file.close()
        check getFilePermissions(path) == {fpUserRead, fpUserWrite}
