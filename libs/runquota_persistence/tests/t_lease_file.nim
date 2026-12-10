## The lease file module (`runquota_persistence/crash_recovery`) on its own:
## what a daemon writes is what the next one reads, and every rule that
## makes a file unreadable refuses it rather than skipping what it cannot
## read (the user book's "Running leases across a restart").
##
## The daemon's behaviour over a real restart is
## `tests/integration/t_restarted_daemon_charges_running_leases` and its
## siblings; this file pins the module's own contract, case by case, on a
## real file in a scratch directory. NO MOCKS.

import std/[monotimes, os, sets, strutils, tempfiles, times, unittest]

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
      for i in 0 ..< 40:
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
      old.originRunId = 0xFFFF'u64   # not written in version 1
      old.parentLeaseId = 2          # not written in version 1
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
