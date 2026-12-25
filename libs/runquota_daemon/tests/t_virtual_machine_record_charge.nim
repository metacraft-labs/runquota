## What the lease file records for a registered virtual machine, and what a
## restarted daemon charges for it.
##
## A linked VM whose guest is idle is charged what the guest's leases hold
## (0 CPU), and the host lends its vCPUs to host leases. The link is a
## connection, so it ends with the daemon: after a restart the VM is
## UNLINKED until its guest links again, and an unlinked VM counts at its
## full shape. The record must therefore hold the shape, not the lowered
## charge, or the next daemon reloads a running VM at 0 CPU and over-admits
## by its whole vCPUs.
##
## These cases drive two daemon objects over one real lease file in the
## same directory: the first registers, starts and links a VM and is then
## dropped WITHOUT closing anything (a crash: the file stays as it was
## written); the second starts on the same endpoint and reloads the file.
## The VM's "process" is this test process, so it is alive throughout.
##
## NO MOCKS: the real daemon state machine, the real lease file and the
## real admission check.

import std/[os, tables, unittest]

import runquota_core
import runquota_protocol
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_ipc
import runquota_persistence/crash_recovery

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
  result = getTempDir() / ("rq-vm-record-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(result)
  createDir(result)

suite "a linked VM across a daemon restart":
  test "CONTROL: linked and idle, the VM lends its vCPUs to the host":
    let root = scratchRoot("control")
    defer: removeDir(root)
    var daemon = testDaemon(root, "rq-vm-control")
    daemon.startLeaseFile()
    require daemon.leaseFile.state == lfsOpen
    let vm = daemon.registerAndStartVm()
    check not daemon.cpuFits(BudgetCpu - VmCpu + 1000)
    daemon.linkIdle()
    check daemon.leases[vm].resources.cpu.value == 0'u32
    check daemon.cpuFits(BudgetCpu)
    daemon.leaseFile.close()

  test "the record holds the VM's full shape, also while its idle guest " &
      "is linked":
    let root = scratchRoot("record")
    defer: removeDir(root)
    var daemon = testDaemon(root, "rq-vm-record")
    daemon.startLeaseFile()
    let vm = daemon.registerAndStartVm()
    daemon.linkIdle()
    require daemon.leases[vm].resources.cpu.value == 0'u32
    let load = loadLeaseFile(daemon.leaseFile.path)
    require load.verdict == lfvRead
    require load.records.len == 1
    # Every dimension of the registered shape: CPU and memory.
    check load.records[0].cpuMilli == VmCpu
    check load.records[0].memoryBytes == VmMemory
    daemon.leaseFile.close()

  test "UNCHANGED: a VM lease without a link writes exactly what it wrote " &
      "before, its full shape":
    let root = scratchRoot("unlinked")
    defer: removeDir(root)
    var daemon = testDaemon(root, "rq-vm-unlinked")
    daemon.startLeaseFile()
    let vm = daemon.registerAndStartVm()
    # The charge path a link would take, with nothing linked: unchanged.
    daemon.applyVmCharge(vm)
    check daemon.leases[vm].resources.cpu.value == VmCpu
    let load = loadLeaseFile(daemon.leaseFile.path)
    require load.verdict == lfvRead
    require load.records.len == 1
    check load.records[0].cpuMilli == VmCpu
    check load.records[0].memoryBytes == 2'u64 * GiB
    daemon.leaseFile.close()

  test "a file written afresh while the idle guest is linked records the " &
      "VM's full shape too":
    # `recreateLeaseFile` (a refused file removed while leases run) writes
    # every running lease's record from the lease itself.
    let root = scratchRoot("recreate")
    defer: removeDir(root)
    var daemon = testDaemon(root, "rq-vm-recreate")
    daemon.startLeaseFile()
    let vm = daemon.registerAndStartVm()
    daemon.linkIdle()
    require daemon.leases[vm].resources.cpu.value == 0'u32
    daemon.recreateLeaseFile()
    let load = loadLeaseFile(daemon.leaseFile.path)
    require load.verdict == lfvRead
    require load.records.len == 1
    # Every dimension of the registered shape: CPU and memory.
    check load.records[0].cpuMilli == VmCpu
    check load.records[0].memoryBytes == VmMemory
    daemon.leaseFile.close()

  test "after a crash the next daemon charges the running VM its full " &
      "shape: 2 host CPUs no longer fit beside a 2-CPU host lease":
    # The way: linked and lowered; a crash; the next daemon charges every
    # dimension of the full shape. (Linked again, and lowered again, needs
    # the record to name the VM, which it does not yet.)
    let root = scratchRoot("crash")
    defer: removeDir(root)
    block first:
      var daemon = testDaemon(root, "rq-vm-crash")
      daemon.startLeaseFile()
      let vm = daemon.registerAndStartVm()
      daemon.linkIdle()
      # Linked and lowered: CPU 0, the memory still the shape's.
      require daemon.leases[vm].resources.cpu.value == 0'u32
      require daemon.leases[vm].resources.memory.value == VmMemory
      # Beside a 2-CPU host lease, 2 more CPUs fit.
      require daemon.cpuFits(BudgetCpu)
      # A crash: nothing is closed or released.
    var next = testDaemon(root, "rq-vm-crash")
    next.startLeaseFile()
    require next.leaseFile.state == lfsOpen
    check next.leaseFileRecharged == 1
    # The reloaded VM lease, every dimension at the registered shape.
    var reloaded = 0
    for lease in next.leases.values:
      if lease.recharged:
        inc reloaded
        check lease.resources.cpu.value == VmCpu
        check lease.resources.memory.value == VmMemory
    check reloaded == 1
    # Unlinked now (the link ended with the old daemon): the full shape.
    let host = next.createQueuedLease(sessionId(1'u64), next.nextLeaseId,
      "host job", "", resourceVector(milliCpu(BudgetCpu - VmCpu),
        bytes(1'u64 * GiB)), priorityNormal, leasePurposeWork)
    discard next.tryPromoteQueued()
    check next.leases[host.id.value].state == leaseStateGranted
    check not next.cpuFits(BudgetCpu - VmCpu)
    check not next.cpuFits(1000)
    next.leaseFile.close()
