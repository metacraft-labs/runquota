## A VM's row survives a daemon restart, so its guest can link again.
##
## The link is a connection and ends with the daemon. The record of the
## VM's lease therefore carries the VM's row (kind 2 of the lease file's
## entries: name, shape, link kind, vsock CID, restarts). The next daemon
## rebuilds the row from it, unlinked and at the full shape, and the guest,
## which reconnects by itself, links again by its CID. The new run's record
## holds the entry written afresh from the rebuilt row -- one entry of kind
## 2, never two -- so it also survives a second restart.
##
## These cases drive daemon objects over one real lease file in the same
## directory, as t_virtual_machine_record_charge does: each is dropped
## WITHOUT closing anything (a crash) and the next starts on the same
## endpoint. The VM's "process" is this test process (alive), or a child
## that the case ends. NO MOCKS: the real daemon state machine, the real
## lease file and the real admission check.

import std/[options, os, osproc, strutils, tables, unittest]

import runquota_core
import runquota_protocol
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_ipc
import runquota_persistence/crash_recovery
import runquota_daemon/vm_records
import runquota_daemon/child_identity
import runquota_daemon/host_administrator

const
  GiB = 1024'u64 * 1024'u64 * 1024'u64
  BudgetCpu = 4000'u32
  VmCpu = 2000'u32
  VmCid = 42'u32
  VmMemory = 2'u64 * GiB

proc endpointIn(directory, name: string): Endpoint =
  when defined(windows):
    namedPipeEndpoint(r"\\.\pipe\" & name)
  else:
    unixEndpoint(directory / (name & ".sock"))

proc testDaemon(root, name: string): RunQuotaDaemon =
  writeFile(root / "runquotad.toml",
    "schema = \"runquota.host-config.v1\"\n")
  writeFile(root / "cpu",
    "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
  var config = defaultDaemonConfig(endpointIn(root, name))
  config.hostIdentityFilePath = root / "host-id"
  config.cpuSlots = milliCpu(BudgetCpu)
  config.memoryBytes = bytes(16'u64 * GiB)
  config.builtinCpuSlots = milliCpu(BudgetCpu)
  config.builtinMemoryBytes = bytes(16'u64 * GiB)
  config.estimateDbPath = root / "estimates.db"
  config.observationDbPath = root / "observations.db"
  config.hostConfigPath = root / "runquotad.toml"
  config.writeStatsDisabled = true
  config.resolveBudget(readHostConfig(config.hostConfigPath))
  config.cpuPressureFile = root / "cpu"
  config.loadFile = root / "load"
  # Memory of its own too: the host's free memory must not decide whether a
  # lease is granted here. 32 GiB, all of it available.
  createDir(root / "proc")
  writeFile(root / "proc" / "meminfo",
    "MemTotal:       " & $(32'u64 * 1024 * 1024) & " kB\n" &
    "MemFree:        " & $(32'u64 * 1024 * 1024) & " kB\n" &
    "MemAvailable:   " & $(32'u64 * 1024 * 1024) & " kB\n")
  config.procRoot = root / "proc"
  result = initDaemon(config)
  result.sessions[1'u64] = SessionRow(id: sessionId(1'u64), name: "s",
    peer: PeerIdentity(kind: peerIdentityUser,
      processId: uint64(getCurrentProcessId()),
      userId: 1001'u64, groupId: 1001'u64))

proc registerAndStartVm(daemon: var RunQuotaDaemon): uint64 =
  ## `RegisterVirtualMachine`, then `VirtualMachineStarted` with this
  ## process as the VM's and a vsock CID.
  let lease = daemon.createQueuedLease(sessionId(1'u64), daemon.nextLeaseId,
    "vm", "", resourceVector(milliCpu(VmCpu), bytes(2'u64 * GiB)),
    priorityNormal, leasePurposeWork)
  result = lease.id.value
  daemon.virtualMachines[result] = VirtualMachineRow(leaseId: result,
    name: "vm", shapeCpuMilli: VmCpu, memoryBytes: 2'u64 * GiB)
  discard daemon.tryPromoteQueued()
  require daemon.leases[result].state == leaseStateGranted
  require daemon.startVirtualMachine(result, uint64(getCurrentProcessId()),
    vmLinkVsock, VmCid) == ""
  require daemon.leases[result].state == leaseStateRunning

proc linkIdle(daemon: var RunQuotaDaemon) =
  ## The guest's daemon links, holding nothing: the VM is charged 0 CPU.
  var lease = 0'u64
  discard daemon.attachVmLink(7'u64, VmCid, MachineLinkMessage(
    guestVersion: "g", budgetCpuMilli: VmCpu, grantedCpuMilli: 0'u32), lease)
  require lease != 0'u64

proc cpuFits(daemon: RunQuotaDaemon; milli: uint32): bool =
  daemon.fitsNow(resourceVector(milliCpu(milli), bytes(1'u64 * GiB)), "")

proc scratchRoot(tag: string): string =
  result = getTempDir() / ("rq-vm-relink-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(result)
  createDir(result)

proc linkAgain(daemon: var RunQuotaDaemon; linkId: uint64;
               cid = VmCid): uint64 =
  ## The guest's daemon links again by its CID, idle.
  discard daemon.attachVmLink(linkId, cid, MachineLinkMessage(
    guestVersion: "g", budgetCpuMilli: VmCpu, grantedCpuMilli: 0'u32), result)

proc theVm(daemon: RunQuotaDaemon): uint64 =
  ## The one recharged lease's id.
  for lease in daemon.leases.values:
    if lease.recharged: return lease.id.value

proc vmEntries(daemon: RunQuotaDaemon; leaseId: uint64): int =
  for entry in daemon.leaseRecordOf(daemon.leases[leaseId]).entries:
    if entry.kind == EntryVirtualMachine: inc result

proc registerVm(daemon: var RunQuotaDaemon; name: string): uint64 =
  ## A VM registered under `name` and granted, not started.
  let lease = daemon.createQueuedLease(sessionId(1'u64), daemon.nextLeaseId,
    "vm", "", resourceVector(milliCpu(VmCpu), bytes(1'u64 * GiB)),
    priorityNormal, leasePurposeWork)
  result = lease.id.value
  daemon.virtualMachines[result] = VirtualMachineRow(leaseId: result,
    name: name, shapeCpuMilli: VmCpu, memoryBytes: 1'u64 * GiB,
    ownerKey: ownerKeyOf(daemon.sessions[1'u64].peer))
  discard daemon.tryPromoteQueued()
  require daemon.leases[result].state == leaseStateGranted

proc startVm(daemon: var RunQuotaDaemon; name: string; cid: uint32;
             pid = uint64(getCurrentProcessId());
             kind = vmLinkVsock): uint64 =
  ## A VM registered under `name`, started with `pid` (this process unless
  ## given) and `cid`.
  result = daemon.registerVm(name)
  require daemon.startVirtualMachine(result, pid, kind, cid) == ""

proc forgeBytes(daemon: var RunQuotaDaemon; vm: uint64; bytes: string) =
  ## Rewrite `vm`'s record with `bytes` as its kind-2 entry, the record's
  ## charge unchanged (the full shape): what a file could hold whose entry
  ## no longer matches its lease.
  daemon.virtualMachines.del(vm)
  var lease = daemon.leases[vm]
  require lease.resources.cpu.value == VmCpu
  lease.fileEntries = @[LeaseEntry(kind: EntryVirtualMachine, bytes: bytes)]
  daemon.commitFileSlot(lease)
  daemon.leases[vm] = lease

proc forgeEntry(daemon: var RunQuotaDaemon; vm: uint64;
                entry: VirtualMachineRow) =
  daemon.forgeBytes(vm, encodeVmEntry(entry))

proc unreadableStamp(processId: uint64): uint64 =
  ## A VM process the daemon may not read: its start stamp is 0.
  0'u64

proc laterStamp(processId: uint64): uint64 =
  ## The process's id now names a process that started later.
  processStartStamp(processId) + 1'u64

proc rechargedWithoutRow(daemon: RunQuotaDaemon): seq[uint64] =
  for lease in daemon.leases.values:
    if lease.recharged and not daemon.virtualMachines.hasKey(lease.id.value):
      result.add(lease.id.value)

suite "kind 2: a VM's row in its lease's record":
  test "it encodes and decodes, and refuses what is not a VM's row":
    let row = VirtualMachineRow(name: "vm-1", shapeCpuMilli: 2000'u32,
      linkKind: vmLinkVsock, vsockCid: 42'u32, restarts: 3'u64)
    let bytes = encodeVmEntry(row)
    check bytes.len == 4 + 14
    var back = VirtualMachineRow()
    check decodeVmEntry(bytes, back)
    check back.name == "vm-1" and back.shapeCpuMilli == 2000'u32
    check back.linkKind == vmLinkVsock and back.vsockCid == 42'u32
    check back.restarts == 3'u64 and back.linkId == 0'u64
    # The longest: a 64-byte name, 78 bytes in all.
    check encodeVmEntry(VirtualMachineRow(name: 'n'.repeat(64),
      linkKind: vmLinkNone)).len == 78
    # Not stored: a name the registry would not take, a CID that is no
    # guest's.
    check encodeVmEntry(VirtualMachineRow(name: "")) == ""
    check encodeVmEntry(VirtualMachineRow(name: "a\tb")) == ""
    check encodeVmEntry(VirtualMachineRow(name: "x", linkKind: vmLinkVsock,
      vsockCid: 2'u32)) == ""
    # Refused, and the row left as it was: a byte short or over, an unknown
    # link kind, a vsock CID of 0.
    var untouched = VirtualMachineRow(name: "keep")
    check not decodeVmEntry(bytes[0 ..< ^1], untouched)
    check not decodeVmEntry(bytes & "\0", untouched)
    var badKind = bytes
    badKind[1 + 4 + 4] = char(7)
    check not decodeVmEntry(badKind, untouched)
    var noCid = bytes
    for i in 0 .. 3: noCid[1 + 4 + 4 + 1 + i] = char(0)
    check not decodeVmEntry(noCid, untouched)
    # A name the registry would not take: a control character.
    var badName = bytes
    badName[1 + 1] = '\t'
    check not decodeVmEntry(badName, untouched)
    # No link, yet a CID.
    let unlinked = encodeVmEntry(VirtualMachineRow(name: "u",
      shapeCpuMilli: 1000'u32, linkKind: vmLinkNone))
    var unlinkedCid = unlinked
    unlinkedCid[1 + 1 + 4 + 1] = char(5)
    check decodeVmEntry(unlinked, untouched)
    untouched = VirtualMachineRow(name: "keep")
    check not decodeVmEntry(unlinkedCid, untouched)
    check untouched.name == "keep"

suite "a VM's guest links again after the daemon restarts":
  test "linked and lowered; a crash; the next daemon has the VM unlinked " &
      "at its full shape, its guest links again and it is lowered again; " &
      "and so after a second crash in a row":
    let root = scratchRoot("again")
    defer: removeDir(root)
    block first:
      var daemon = testDaemon(root, "rq-vm-again")
      daemon.startLeaseFile()
      let vm = daemon.registerAndStartVm()
      daemon.linkIdle()
      require daemon.leases[vm].resources.cpu.value == 0'u32
      check daemon.vmEntries(vm) == 1
    for restart in 1 .. 2:
      checkpoint "restart " & $restart
      var next = testDaemon(root, "rq-vm-again")
      next.startLeaseFile()
      require next.leaseFile.state == lfsOpen
      check next.leaseFileRecharged == 1
      let vm = next.theVm
      require vm != 0'u64
      # The row is back, under the lease's new id, unlinked.
      require next.virtualMachines.hasKey(vm)
      let row = next.virtualMachines[vm]
      check row.name == "vm" and row.vsockCid == VmCid
      check row.linkKind == vmLinkVsock and not row.linked
      check row.processId == uint64(getCurrentProcessId())
      # Unlinked: the full shape; 2 host CPUs do not fit beside it plus 1.
      check next.leases[vm].resources.cpu.value == VmCpu
      check not next.cpuFits(BudgetCpu - VmCpu + 1000)
      # The entry read is not carried (the row is its one source), and the
      # record of this run holds exactly ONE entry of kind 2.
      check next.leases[vm].fileEntries.len == 0
      check next.leases[vm].vmEntryProblem == ""
      check next.vmEntries(vm) == 1
      # A link from another CID finds no VM.
      var other = 0'u64
      discard next.attachVmLink(90'u64, VmCid + 1, MachineLinkMessage(
        guestVersion: "g", budgetCpuMilli: VmCpu), other)
      check other == 0'u64
      # The guest links again by its CID, idle: lowered again, and the host
      # has its CPUs back.
      check next.linkAgain(91'u64) == vm
      check next.leases[vm].resources.cpu.value == 0'u32
      check next.cpuFits(BudgetCpu)
      # A crash again (the loop's next round reads what this one wrote).

  test "a VM whose process is gone when the daemon restarts gets no VM " &
      "row, and its lease is released at the first admission decision":
    let root = scratchRoot("gone")
    defer: removeDir(root)
    let child = startProcess("sleep", args = ["60"], options = {poUsePath})
    defer: child.close()
    block first:
      var daemon = testDaemon(root, "rq-vm-gone")
      daemon.startLeaseFile()
      let lease = daemon.createQueuedLease(sessionId(1'u64),
        daemon.nextLeaseId, "vm", "", resourceVector(milliCpu(VmCpu),
          bytes(2'u64 * GiB)), priorityNormal, leasePurposeWork)
      let vm = lease.id.value
      daemon.virtualMachines[vm] = VirtualMachineRow(leaseId: vm,
        name: "vm", shapeCpuMilli: VmCpu, memoryBytes: 2'u64 * GiB)
      discard daemon.tryPromoteQueued()
      require daemon.startVirtualMachine(vm, uint64(child.processID),
        vmLinkVsock, VmCid) == ""
    child.terminate()
    discard child.waitForExit()
    var next = testDaemon(root, "rq-vm-gone")
    next.startLeaseFile()
    require next.leaseFileRecharged == 1
    # The entry binds nothing: no VM row, and the lease says why. Until the
    # first admission decision the lease is still charged its record.
    check next.virtualMachines.len == 0
    let vm = next.theVm
    check next.leases[vm].vmEntryProblem == "the VM's process " &
      $child.processID & " is gone"
    check not next.cpuFits(BudgetCpu)
    discard next.tryPromoteQueued()
    check not next.leases.hasKey(vm)
    check next.cpuFits(BudgetCpu)
    next.leaseFile.close()

suite "an entry is used only when it binds to its lease":
  test "an entry whose shape is not the record's charge is ignored: it " &
      "neither lowers nor raises the charge (CONTROL: the matching shape " &
      "is restored)":
    for (shape, binds) in [(VmCpu, true), (500'u32, false),
                           (BudgetCpu, false)]:
      checkpoint "entry shape " & $shape
      let root = scratchRoot("shape-" & $shape)
      defer: removeDir(root)
      block first:
        var daemon = testDaemon(root, "rq-vm-shape")
        daemon.startLeaseFile()
        let vm = daemon.startVm("vm", VmCid)
        daemon.forgeEntry(vm, VirtualMachineRow(name: "vm",
          shapeCpuMilli: shape, linkKind: vmLinkVsock, vsockCid: VmCid))
      var next = testDaemon(root, "rq-vm-shape")
      next.startLeaseFile()
      require next.leaseFileRecharged == 1
      let vm = next.theVm
      check next.virtualMachines.hasKey(vm) == binds
      # Not used: the reason on the lease, and in `lease_file.entries`.
      if binds:
        check next.leases[vm].vmEntryProblem == ""
        check next.leaseFileEntriesJson(Viewer(administrator: true)) == "{\"affected\":0,\"leases\":[]}"
      else:
        check next.leases[vm].vmEntryProblem.startsWith(
          "the VM entry's shape (" & $shape & " milli-CPU)")
        check next.leaseFileEntriesJson(Viewer(administrator: true)).contains("the VM entry's shape")
      # Never written on: the next record holds no kind 2 for it.
      check next.vmEntries(vm) == (if binds: 1 else: 0)
      # Either way the lease charges the record's full shape, and so does
      # the record this run writes.
      check next.leases[vm].resources.cpu.value == VmCpu
      check next.leaseRecordOf(next.leases[vm]).cpuMilli == VmCpu
      check not next.cpuFits(BudgetCpu - VmCpu + 1000)
      check next.cpuFits(BudgetCpu - VmCpu)
      # Only a bound entry lets its guest link (and lower the charge).
      check (next.linkAgain(91'u64) == vm) == binds
      check next.leases[vm].resources.cpu.value ==
        (if binds: 0'u32 else: VmCpu)
      next.leaseFile.close()

  test "an entry whose CID, or whose name under the same owner, another " &
      "restored VM already has is ignored: that lease stays at its full " &
      "shape, and a link by the CID lowers only the one bound VM":
    for clash in ["cid", "name"]:
      checkpoint clash
      let root = scratchRoot("clash-" & clash)
      defer: removeDir(root)
      block first:
        var daemon = testDaemon(root, "rq-vm-clash")
        daemon.startLeaseFile()
        discard daemon.startVm("vm", VmCid)
        let second = daemon.startVm("vm2", VmCid + 1)
        if clash == "cid":
          daemon.forgeEntry(second, VirtualMachineRow(name: "vm2",
            shapeCpuMilli: VmCpu, linkKind: vmLinkVsock, vsockCid: VmCid))
        else:
          daemon.forgeEntry(second, VirtualMachineRow(name: "vm",
            shapeCpuMilli: VmCpu, linkKind: vmLinkVsock,
            vsockCid: VmCid + 1))
      var next = testDaemon(root, "rq-vm-clash")
      next.startLeaseFile()
      require next.leaseFileRecharged == 2
      # Exactly one of the two is restored; the other is a plain lease.
      check next.virtualMachines.len == 1
      let unbound = next.rechargedWithoutRow
      check unbound.len == 1
      if next.virtualMachines.len == 1 and unbound.len == 1:
        var bound = 0'u64
        for id in next.virtualMachines.keys: bound = id
        check next.leases[unbound[0]].resources.cpu.value == VmCpu
        check next.leases[bound].resources.cpu.value == VmCpu
        check next.leases[unbound[0]].vmEntryProblem.startsWith(
          if clash == "cid": "another restored VM has vsock CID "
          else: "another restored VM of the same owner is named vm")
        check next.leases[bound].vmEntryProblem == ""
        # Both at their full shape: nothing more fits.
        check not next.cpuFits(1000)
        # The bound VM's guest links again by ITS CID: only it is lowered.
        check next.linkAgain(91'u64, next.virtualMachines[bound].vsockCid) ==
          bound
        check next.leases[bound].resources.cpu.value == 0'u32
        check next.leases[unbound[0]].resources.cpu.value == VmCpu
      next.leaseFile.close()

  test "an entry that cannot be read is ignored, said so, and the lease " &
      "keeps its full charge":
    let root = scratchRoot("unreadable")
    defer: removeDir(root)
    block first:
      var daemon = testDaemon(root, "rq-vm-unreadable")
      daemon.startLeaseFile()
      let vm = daemon.startVm("vm", VmCid)
      daemon.forgeBytes(vm, "not a VM row")
    var next = testDaemon(root, "rq-vm-unreadable")
    next.startLeaseFile()
    require next.leaseFileRecharged == 1
    let vm = next.theVm
    check not next.virtualMachines.hasKey(vm)
    check next.leases[vm].vmEntryProblem == "the VM entry cannot be read"
    check next.leaseFileEntriesJson(Viewer(administrator: true)).contains("the VM entry cannot be read")
    check next.leases[vm].resources.cpu.value == VmCpu
    check next.linkAgain(91'u64) == 0'u64
    check next.leases[vm].resources.cpu.value == VmCpu
    next.leaseFile.close()

  test "a VM entry's problem is named to its owner and to an " &
      "administrator only; anyone else sees it counted":
    let root = scratchRoot("viewers")
    defer: removeDir(root)
    block first:
      var daemon = testDaemon(root, "rq-vm-viewers")
      daemon.startLeaseFile()
      let vm = daemon.startVm("vm", VmCid)
      daemon.forgeBytes(vm, "not a VM row")
    var next = testDaemon(root, "rq-vm-viewers")
    next.startLeaseFile()
    require next.leaseFileRecharged == 1
    let vm = next.theVm
    require next.leases[vm].vmEntryProblem == "the VM entry cannot be read"
    # The recharged lease keeps its owner: the session's user, 1001.
    check ownerIdOf(next.leases[vm].peer) == some(1001'i64)
    let named = "{\"affected\":1,\"leases\":[{\"lease_id\":" & $vm &
      ",\"kinds_left_out\":[],\"problem\":\"the VM entry cannot be read\"}]}"
    let counted = "{\"affected\":1,\"leases\":[]}"
    check next.leaseFileEntriesJson(Viewer(administrator: true)) == named
    check next.leaseFileEntriesJson(Viewer(owner: some(1001'i64))) == named
    # Another user, and a caller the transport could not identify.
    check next.leaseFileEntriesJson(Viewer(owner: some(2002'i64))) == counted
    check next.leaseFileEntriesJson(Viewer(owner: none(int64))) == counted
    next.leaseFile.close()

  test "a VM entry with no room in its record is named in " &
      "lease_file.entries (CONTROL: with room, nothing is named)":
    let root = scratchRoot("noroom")
    defer: removeDir(root)
    var daemon = testDaemon(root, "rq-vm-noroom")
    daemon.startLeaseFile()
    let vm = daemon.startVm("vm", VmCid)
    check daemon.leaseRecordOf(daemon.leases[vm]).entriesLeftOut.len == 0
    check daemon.leaseFileEntriesJson(Viewer(administrator: true)) == "{\"affected\":0,\"leases\":[]}"
    # A carried entry of a kind this build does not read (a newer
    # release's), stored before the VM's, large enough that the 25 bytes of
    # the VM's entry no longer fit. (A class or machine id cannot do it:
    # `fitsRecord` keeps them to the oldest slot size, half a slot.)
    var lease = daemon.leases[vm]
    var length = 1
    while true:
      lease.fileEntries = @[LeaseEntry(kind: 9'u16, bytes: 'x'.repeat(length))]
      let leftOut = daemon.leaseRecordOf(lease).entriesLeftOut
      if 9'u16 in leftOut or EntryVirtualMachine in leftOut:
        break
      inc length
    require 9'u16 notin daemon.leaseRecordOf(lease).entriesLeftOut
    require EntryVirtualMachine in daemon.leaseRecordOf(lease).entriesLeftOut
    daemon.leases[vm] = lease
    check daemon.leaseFileEntriesJson(Viewer(administrator: true)).contains(
      "\"lease_id\":" & $vm &
      ",\"kinds_left_out\":[2]")
    # The same with NO other entry: a named pool, which is given room before
    # the entries, leaves too little. Only the VM's own entry is missing,
    # and it is still named.
    lease.fileEntries = @[]
    length = 1
    while length < SlotSize:
      lease.resources.namedPools = @[NamedPoolDemand(name: 'p'.repeat(length),
        units: 1'u32)]
      if EntryVirtualMachine in daemon.leaseRecordOf(lease).entriesLeftOut:
        break
      inc length
    require EntryVirtualMachine in daemon.leaseRecordOf(lease).entriesLeftOut
    require lease.fileEntries.len == 0 and lease.witness.path.len == 0
    daemon.leases[vm] = lease
    check daemon.leaseFileEntriesJson(Viewer(administrator: true)).contains(
      "\"lease_id\":" & $vm &
      ",\"kinds_left_out\":[2]")
    daemon.leaseFile.close()

suite "which recorded VM binds after a restart":
  test "a VM that never started has no entry: its lease comes back as a " &
      "plain lease at its charge, not as a started VM":
    let root = scratchRoot("never-started")
    defer: removeDir(root)
    block first:
      var daemon = testDaemon(root, "rq-vm-never-started")
      daemon.startLeaseFile()
      let vm = daemon.registerVm("idle")
      # Its holder runs as the lease's child (this process stands for it),
      # recorded as the daemon records any child, before any VM start.
      var lease = daemon.leases[vm]
      daemon.transitionLeaseState(lease, leaseStateRunning)
      lease.childProcessId = uint64(getCurrentProcessId())
      lease.childStartStamp = processStartStamp(lease.childProcessId)
      daemon.commitFileSlot(lease)
      daemon.leases[vm] = lease
      require lease.fileSlotCommitted
      check daemon.leaseRecordOf(daemon.leases[vm]).entryOf(
        EntryVirtualMachine).isNone
    var next = testDaemon(root, "rq-vm-never-started")
    next.startLeaseFile()
    require next.leaseFileRecharged == 1
    check next.virtualMachines.len == 0
    for lease in next.leases.values:
      check lease.vmEntryProblem == ""
      check lease.resources.cpu.value == VmCpu
    next.leaseFile.close()

  test "of two records with one vsock CID, the VM that started last binds; " &
      "a record whose VM is gone binds nothing":
    for olderGone in [false, true]:
      checkpoint "the older VM's process gone: " & $olderGone
      let root = scratchRoot("latest-" & $olderGone)
      defer: removeDir(root)
      # Two VM processes, started a tick apart: the first lease's is the
      # OLDER, so the file's order alone would bind the wrong one.
      let older = startProcess("sleep", args = ["60"], options = {poUsePath})
      defer: older.close()
      sleep(100)
      let newer = startProcess("sleep", args = ["60"], options = {poUsePath})
      defer:
        newer.terminate()
        discard newer.waitForExit()
        newer.close()
      var first, second = 0'u64
      block recorded:
        var daemon = testDaemon(root, "rq-vm-latest")
        daemon.startLeaseFile()
        first = daemon.startVm("vm", VmCid, uint64(older.processID))
        second = daemon.startVm("vm2", VmCid + 1, uint64(newer.processID))
        # The second record claims the first one's CID, as a restart in
        # place that crashed between its two writes would leave it.
        daemon.forgeEntry(second, VirtualMachineRow(name: "vm2",
          shapeCpuMilli: VmCpu, linkKind: vmLinkVsock, vsockCid: VmCid))
      if olderGone:
        older.terminate()
        discard older.waitForExit()
      var next = testDaemon(root, "rq-vm-latest")
      next.startLeaseFile()
      require next.leaseFileRecharged == 2
      var bound, unbound = 0'u64
      for lease in next.leases.values:
        if lease.childProcessId == uint64(
            newer.processID): bound = lease.id.value
        if lease.childProcessId == uint64(
            older.processID): unbound = lease.id.value
      require bound != 0'u64 and unbound != 0'u64
      check next.virtualMachines.len == 1
      check next.virtualMachines.hasKey(bound)
      check next.leases[bound].vmEntryProblem == ""
      check next.leases[unbound].vmEntryProblem ==
        (if olderGone: "the VM's process " & $older.processID & " is gone"
          else: "another restored VM has vsock CID " & $VmCid)
      check next.linkAgain(91'u64, VmCid) == bound
      if not olderGone:
        older.terminate()
        discard older.waitForExit()
      next.leaseFile.close()

  test "a record that names no VM process binds nothing":
    let root = scratchRoot("no-process")
    defer: removeDir(root)
    block first:
      var daemon = testDaemon(root, "rq-vm-no-process")
      daemon.startLeaseFile()
      let vm = daemon.startVm("vm", VmCid)
      var lease = daemon.leases[vm]
      lease.childProcessId = 0'u64
      daemon.commitFileSlot(lease)
      daemon.leases[vm] = lease
    var next = testDaemon(root, "rq-vm-no-process")
    next.startLeaseFile()
    require next.leaseFileRecharged == 1
    check next.virtualMachines.len == 0
    for lease in next.leases.values:
      check lease.vmEntryProblem == "the record names no VM process"
    next.leaseFile.close()

  test "a record whose VM process id another process now has binds " &
      "nothing (CONTROL: the same record with its own stamp binds)":
    for reused in [false, true]:
      checkpoint "the recorded start stamp is not the process's: " & $reused
      let root = scratchRoot("reused-" & $reused)
      defer: removeDir(root)
      block first:
        var daemon = testDaemon(root, "rq-vm-reused")
        daemon.startLeaseFile()
        let vm = daemon.startVm("vm", VmCid)
        if reused:
          # The record names this process with another start stamp: what
          # a pid handed on to another process looks like.
          var lease = daemon.leases[vm]
          require lease.childStartStamp != 0'u64
          inc lease.childStartStamp
          daemon.commitFileSlot(lease)
          daemon.leases[vm] = lease
      var next = testDaemon(root, "rq-vm-reused")
      next.startLeaseFile()
      require next.leaseFileRecharged == 1
      let vm = next.theVm
      if reused:
        check next.virtualMachines.len == 0
        check next.leases[vm].vmEntryProblem == "the VM's process " &
          $getCurrentProcessId() & " was replaced by another process of " &
          "that id"
      else:
        check next.virtualMachines.len == 1
        check next.leases[vm].vmEntryProblem == ""
      next.leaseFile.close()

  test "a record with no start stamp for its VM process binds nothing, " &
      "though the process runs, and its CID and name stay free " &
      "(CONTROL: the same record with its stamp binds)":
    # What an old record holds, or one written while the process could not
    # be read: a pid with stamp 0. The pid alone cannot tell this process
    # from another given its id later, so it may not take the VM's place.
    for stamped in [true, false]:
      checkpoint "the record carries the process's start stamp: " & $stamped
      let root = scratchRoot("unstamped-" & $stamped)
      defer: removeDir(root)
      block first:
        var daemon = testDaemon(root, "rq-vm-unstamped")
        daemon.startLeaseFile()
        let vm = daemon.startVm("vm", VmCid)
        var lease = daemon.leases[vm]
        require lease.childProcessId == uint64(getCurrentProcessId())
        require lease.childStartStamp != 0'u64
        if not stamped:
          lease.childStartStamp = 0'u64
        daemon.commitFileSlot(lease)
        daemon.leases[vm] = lease
      var next = testDaemon(root, "rq-vm-unstamped")
      next.startLeaseFile()
      require next.leaseFileRecharged == 1
      let vm = next.theVm
      if stamped:
        check next.virtualMachines.len == 1
        check next.leases[vm].vmEntryProblem == ""
      else:
        check next.virtualMachines.len == 0
        check next.leases[vm].vmEntryProblem == "the record has no start " &
          "stamp for the VM's process " & $getCurrentProcessId() &
          ", so it cannot be told from a later process of that id"
        # Nothing holds the name or the CID: a new VM of the owner takes both.
        let fresh = next.startVm("vm", VmCid)
        check next.virtualMachines.hasKey(fresh)
        check next.virtualMachines[fresh].vsockCid == VmCid
      next.leaseFile.close()

  test "a VM process whose start stamp is missing on either side cannot " &
      "be told from a later one; with both stamps it can":
    # The check restore and VirtualMachineStarted apply. The cases below
    # take both through the daemon.
    check unstampedProcessProblem(42'u64, 0'u64, 7'u64) == "the record " &
      "has no start stamp for the VM's process 42, so it cannot be told " &
      "from a later process of that id"
    check unstampedProcessProblem(42'u64, 7'u64, 0'u64) == "the start " &
      "stamp of the VM's process 42 cannot be read, so it cannot be told " &
      "from a later process of that id"
    check unstampedProcessProblem(42'u64, 0'u64, 0'u64) == "the record " &
      "has no start stamp for the VM's process 42, so it cannot be told " &
      "from a later process of that id"
    check unstampedProcessProblem(42'u64, 7'u64, 7'u64) == ""
    # A different stamp is not this check's: childVerdict calls that reused.
    check unstampedProcessProblem(42'u64, 7'u64, 8'u64) == ""

  test "a record whose VM process id no kernel here hands out binds " &
      "nothing, whatever its stamp says":
    # A pid above the platform's range has no stamp to read. It was judged
    # gone before this check existed, and still is: this case pins that, it
    # is not evidence for the stamp check.
    let tooLarge = when defined(windows): uint64(high(uint32)) + 7'u64
                   else: uint64(high(int32)) + 7'u64
    let root = scratchRoot("pid-range")
    defer: removeDir(root)
    block first:
      var daemon = testDaemon(root, "rq-vm-pid-range")
      daemon.startLeaseFile()
      let vm = daemon.startVm("vm", VmCid)
      var lease = daemon.leases[vm]
      require lease.childStartStamp != 0'u64
      lease.childProcessId = tooLarge
      daemon.commitFileSlot(lease)
      daemon.leases[vm] = lease
    var next = testDaemon(root, "rq-vm-pid-range")
    next.startLeaseFile()
    require next.leaseFileRecharged == 1
    check next.virtualMachines.len == 0
    check next.leases[next.theVm].vmEntryProblem == "the VM's process " &
      $tooLarge & " is gone"
    next.leaseFile.close()

  test "a record whose VM process cannot be read NOW binds nothing, nor " &
      "one whose process was replaced after it was judged alive " &
      "(CONTROL: read as recorded, it binds)":
    for reader in ["recorded", "unreadable", "later"]:
      checkpoint "the stamp read at restore: " & reader
      let root = scratchRoot("restore-read-" & reader)
      defer: removeDir(root)
      block first:
        var daemon = testDaemon(root, "rq-vm-restore-read")
        daemon.startLeaseFile()
        discard daemon.startVm("vm", VmCid)
      var next = testDaemon(root, "rq-vm-restore-read")
      case reader
      of "unreadable": next.vmProcessStampReader = unreadableStamp
      of "later": next.vmProcessStampReader = laterStamp
      else: discard
      next.startLeaseFile()
      require next.leaseFileRecharged == 1
      let vm = next.theVm
      let pid = $getCurrentProcessId()
      case reader
      of "unreadable":
        check next.virtualMachines.len == 0
        check next.leases[vm].vmEntryProblem == "the start stamp of the " &
          "VM's process " & pid & " cannot be read, so it cannot be told " &
          "from a later process of that id"
      of "later":
        check next.virtualMachines.len == 0
        check next.leases[vm].vmEntryProblem == "the VM's process " & pid &
          " was replaced by another process of that id"
      else:
        check next.virtualMachines.len == 1
        check next.leases[vm].vmEntryProblem == ""
      next.leaseFile.close()

  test "VirtualMachineStarted refuses a process whose start stamp cannot " &
      "be read, and the lease stays granted (CONTROL: readable, accepted)":
    for readable in [true, false]:
      checkpoint "the VM process's stamp can be read: " & $readable
      let root = scratchRoot("start-read-" & $readable)
      defer: removeDir(root)
      var daemon = testDaemon(root, "rq-vm-start-read")
      daemon.startLeaseFile()
      defer: daemon.leaseFile.close()
      if not readable:
        daemon.vmProcessStampReader = unreadableStamp
      let vm = daemon.registerVm("vm")
      let pid = uint64(getCurrentProcessId())
      let answer = daemon.startVirtualMachine(vm, pid, vmLinkVsock, VmCid)
      if readable:
        check answer == ""
        check daemon.leases[vm].state == leaseStateRunning
        check daemon.leases[vm].childStartStamp != 0'u64
      else:
        check answer == "the start stamp of the VM's process " & $pid &
          " cannot be read, so it cannot be told from a later process of " &
          "that id"
        check daemon.leases[vm].state == leaseStateGranted
        check daemon.leases[vm].childProcessId == 0'u64
        check not daemon.virtualMachines[vm].started
        check daemon.virtualMachines[vm].unreportedProcessId == pid

  test "VMs with no link share CID 0: every one of them binds":
    let root = scratchRoot("unlinked")
    defer: removeDir(root)
    block first:
      var daemon = testDaemon(root, "rq-vm-unlinked")
      daemon.startLeaseFile()
      discard daemon.startVm("a", 0'u32, kind = vmLinkNone)
      discard daemon.startVm("b", 0'u32, kind = vmLinkNone)
    var next = testDaemon(root, "rq-vm-unlinked")
    next.startLeaseFile()
    require next.leaseFileRecharged == 2
    check next.virtualMachines.len == 2
    for lease in next.leases.values:
      check lease.vmEntryProblem == ""
    next.leaseFile.close()

  test "a restored VM is still registered: a new VM of the same owner " &
      "cannot take its name, nor start with its vsock CID":
    let root = scratchRoot("reregister")
    defer: removeDir(root)
    block first:
      var daemon = testDaemon(root, "rq-vm-reregister")
      daemon.startLeaseFile()
      discard daemon.startVm("vm", VmCid)
    var next = testDaemon(root, "rq-vm-reregister")
    next.startLeaseFile()
    require next.virtualMachines.len == 1
    let restored = next.theVm
    let owner = ownerKeyOf(next.sessions[1'u64].peer)
    check next.virtualMachineNameTaken(owner, "vm") ==
      "a virtual machine named 'vm' is already registered by this user " &
      "(lease " & $restored & ")"
    # CONTROL: another name is free.
    check next.virtualMachineNameTaken(owner, "vm-new") == ""
    let fresh = next.registerVm("vm-new")
    check next.startVirtualMachine(fresh, uint64(getCurrentProcessId()),
      vmLinkVsock, VmCid) == "vsock CID " & $VmCid &
      " is already registered to another virtual machine (lease " &
      $restored & ")"
    check next.startVirtualMachine(fresh, uint64(getCurrentProcessId()),
      vmLinkVsock, VmCid + 7) == ""
    # Another owner may use the name.
    check next.virtualMachineNameTaken(owner & "-another", "vm") == ""
    next.leaseFile.close()

  test "a restored VM whose process has ended frees its name and its vsock " &
      "CID at once, with no admission decision in between":
    # Each check is asked FIRST once, on a daemon of its own: either must
    # find the lease ended by itself, not after the other ended it.
    for cidFirst in [true, false]:
      checkpoint "the CID asked first: " & $cidFirst
      let root = scratchRoot("ended-" & $cidFirst)
      defer: removeDir(root)
      let child = startProcess("sleep", args = ["60"], options = {poUsePath})
      defer: child.close()
      block first:
        var daemon = testDaemon(root, "rq-vm-ended")
        daemon.startLeaseFile()
        discard daemon.startVm("vm", VmCid, uint64(child.processID))
      var next = testDaemon(root, "rq-vm-ended")
      next.startLeaseFile()
      require next.virtualMachines.len == 1
      let owner = ownerKeyOf(next.sessions[1'u64].peer)
      # CONTROL: while the process runs, the name and the CID stay taken.
      check next.virtualMachineNameTaken(owner, "vm").len > 0
      let fresh = next.registerVm("vm-new")
      check next.startVirtualMachine(fresh, uint64(getCurrentProcessId()),
        vmLinkVsock, VmCid).len > 0
      child.terminate()
      discard child.waitForExit()
      if cidFirst:
        check next.startVirtualMachine(fresh, uint64(getCurrentProcessId()),
          vmLinkVsock, VmCid) == ""
        check next.virtualMachineNameTaken(owner, "vm") == ""
      else:
        check next.virtualMachineNameTaken(owner, "vm") == ""
        check next.virtualMachines.len == 1
        check next.startVirtualMachine(fresh, uint64(getCurrentProcessId()),
          vmLinkVsock, VmCid) == ""
      next.leaseFile.close()

suite "a refused report of the VM's process":
  test "status names the unreported process and why, beside the one last " &
      "accepted; an accepted report clears it":
    let root = scratchRoot("unreported")
    defer: removeDir(root)
    var daemon = testDaemon(root, "rq-vm-unreported")
    let vm = daemon.startVm("vm", VmCid)
    discard daemon.startVm("other", VmCid + 1)
    # CONTROL: nothing refused yet.
    check daemon.virtualMachines[vm].unreportedProcessId == 0'u64
    check "unreported_process" notin virtualMachineJson(
      daemon.virtualMachines[vm], 0'i64, "running", "1001", VmCpu)
    # The VM restarted in place; its new process's report names the other
    # VM's CID and is refused.
    let restarted = startProcess("sleep", args = ["60"], options = {poUsePath})
    defer:
      restarted.terminate()
      discard restarted.waitForExit()
      restarted.close()
    let newPid = uint64(restarted.processID)
    let refusal = daemon.startVirtualMachine(vm, newPid, vmLinkVsock,
      VmCid + 1)
    check refusal.startsWith("vsock CID " & $(VmCid + 1) &
      " is already registered")
    let row = daemon.virtualMachines[vm]
    check row.processId == uint64(getCurrentProcessId())
    check row.unreportedProcessId == newPid
    check row.unreportedProblem == refusal
    check ("\"unreported_process\":{\"process_id\":" & $newPid &
      ",\"problem\":") in virtualMachineJson(row, 0'i64, "running", "1001",
      VmCpu)
    # Shown to the VM's viewers only: its owner and an administrator see
    # the pid and the refusal; another user, and a caller with no
    # credentials, see the VM by its charge alone.
    let unreported = "\"unreported_process\":{\"process_id\":" & $newPid
    check unreported in daemon.virtualMachinesJson(Viewer(administrator: true))
    check unreported in daemon.virtualMachinesJson(Viewer(owner: some(1001'i64)))
    for other in [Viewer(owner: some(2002'i64)), Viewer(owner: none(int64))]:
      let shown = daemon.virtualMachinesJson(other)
      checkpoint shown
      check "unreported_process" notin shown
      check ("\"process_id\":" & $newPid) notin shown
      check "already registered" notin shown
      check "\"other_owner\":true" in shown
    # Reported again with a free CID: accepted, and the note is gone.
    check daemon.startVirtualMachine(vm, newPid, vmLinkVsock, VmCid + 2) == ""
    check daemon.virtualMachines[vm].processId == newPid
    check daemon.virtualMachines[vm].unreportedProcessId == 0'u64
    check daemon.virtualMachines[vm].unreportedProblem == ""
    check "unreported_process" notin daemon.virtualMachinesJson(
      Viewer(administrator: true))

  test "a refusal that names no process, or the process already accepted, " &
      "leaves nothing unreported":
    let root = scratchRoot("unreported-none")
    defer: removeDir(root)
    var daemon = testDaemon(root, "rq-vm-unreported-none")
    let vm = daemon.startVm("vm", VmCid)
    discard daemon.startVm("other", VmCid + 1)
    check daemon.startVirtualMachine(vm, 0'u64, vmLinkVsock, VmCid + 2) ==
      "VirtualMachineStarted needs the VM's process id"
    check daemon.virtualMachines[vm].unreportedProcessId == 0'u64
    # The accepted process, reported again with the other VM's CID.
    check daemon.startVirtualMachine(vm, uint64(getCurrentProcessId()),
      vmLinkVsock, VmCid + 1).startsWith("vsock CID")
    check daemon.virtualMachines[vm].unreportedProcessId == 0'u64
    check daemon.virtualMachines[vm].unreportedProblem == ""
