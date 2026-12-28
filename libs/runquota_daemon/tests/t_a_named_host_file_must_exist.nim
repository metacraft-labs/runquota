## A host file that `runquotad --host-config PATH` named must exist.
##
## Missing, it is refused like a file that does not parse: a reload changes
## nothing (budget, pools and reservations stay as they are) and names the
## path; `runquotad` does not start (`tests/integration/
## t_runquota_config_reload.nim` starts the real binary for that). A missing
## file at the host's OWN path (no flag) stays the empty file. "Named" is the
## flag, `DaemonConfig.hostConfigNamed`, not a path that differs: these cases
## use the same scratch path both ways.
##
## NO MOCKS. A real `RunQuotaDaemon` object reads a real file in a scratch
## directory, laid out as `t_host_config_reload.nim` lays it out.

import std/[options, os, strutils, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_config

const GiB = 1024'u64 * 1024'u64 * 1024'u64

var scratchRoots: seq[string] = @[]

proc scratch(tag: string): string =
  result = getTempDir() / ("runquota-named-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(result)
  createDir(result)
  scratchRoots.add(result)

const Budget = "schema = \"runquota.host-config.v1\"\n[machine]\n" &
  "memory_bytes = 8589934592\ncpu_milli = 8000\n[pools]\ncompile = 2\n" &
  "[reservation.ci]\ncpu-milli = 1000\nmemory-bytes = 1073741824\n"

proc testDaemon(root: string; named: bool): RunQuotaDaemon =
  ## Built-in defaults of 4000m and 2 GiB, then the file at
  ## `root/runquotad.toml`, read as `runquotad` reads it.
  var config = DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(4000),
    memoryBytes: bytes(2'u64 * GiB),
    builtinCpuSlots: milliCpu(4000),
    builtinMemoryBytes: bytes(2'u64 * GiB),
    ioSlots: 8'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    pressureSource: pressureSourceUnavailable,
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db",
    hostConfigPath: root / "runquotad.toml",
    hostConfigNamed: named)
  let host = readHostConfig(config.hostConfigPath, named = named)
  config.resolveBudget(host)
  config.hostConfigSource = host.sourcePath
  result = initDaemon(config)
  result.sessions[1'u64] = SessionRow(id: sessionId(1'u64), name: "one")

proc offer(daemon: var RunQuotaDaemon; memoryGiB: uint64): LeaseRow =
  let lease = daemon.createQueuedLease(sessionId(1'u64), daemon.nextLeaseId,
    "offer", "", resourceVector(milliCpu(1000), bytes(memoryGiB * GiB)),
    priorityNormal, leasePurposeWork)
  discard daemon.tryPromoteQueued()
  daemon.leases[lease.id.value]

template budgetIsTheFiles(daemon: RunQuotaDaemon) =
  ## A template, so that each `check` counts for the case that uses it.
  check daemon.config.machines[DefaultMachineId].memoryBytes.value ==
    8'u64 * GiB
  check daemon.config.cpuSlots.value == 8000'u32
  check daemon.config.namedPoolCaps.getOrDefault("compile") == 2'u32
  check daemon.config.reservations.hasKey("ci")
  check daemon.config.reservations.getOrDefault("ci").cpuMilli == 1000'u64

suite "a host file --host-config named must exist":

  test "a reload of a named file that is gone changes nothing and names it":
    let root = scratch("gone")
    let file = root / "runquotad.toml"
    writeFile(file, Budget)
    var daemon = testDaemon(root, named = true)
    budgetIsTheFiles(daemon)
    let held = daemon.offer(5)
    check held.state == leaseStateGranted

    removeFile(file)
    var said = ""
    try:
      discard daemon.reloadHostConfig()
    except HostConfigError as err:
      said = err.msg
    checkpoint "the refusal: " & said
    check said.startsWith(file & ": ")
    check "no runquota host configuration found at this path" in said
    # The path and the flag: infra names files with --host-config too.
    check "which --host-config names" in said
    budgetIsTheFiles(daemon)
    check daemon.config.hostConfigSource == file
    check daemon.hostConfigReloads == 0'u64
    check daemon.leases[held.id.value].state == leaseStateGranted
    # Still the file's 8 GiB, not the built-in 2: a 2 GiB lease beside the
    # 5 GiB one is granted.
    check daemon.offer(2).state == leaseStateGranted

    # Put back, the same reload goes through.
    writeFile(file, Budget)
    discard daemon.reloadHostConfig()
    check daemon.hostConfigReloads == 1'u64

  test "a named file that is missing at start is refused with its path":
    let root = scratch("start")
    let file = root / "runquotad.toml"
    var said = ""
    try:
      discard readHostConfig(file, named = true)
    except HostConfigError as err:
      said = err.msg
    check said.startsWith(file & ": ")
    check "which --host-config names" in said
    # An EMPTY named file is the defaults, which is how a test asks for them.
    writeFile(file, "")
    let host = readHostConfig(file, named = true)
    check host.sourcePath == file
    check host.memoryBytes.isNone

  test "without the flag a missing file stays the empty file, at the same path":
    let root = scratch("own")
    let file = root / "runquotad.toml"
    check readHostConfig(file).sourcePath == ""
    writeFile(file, Budget)
    var daemon = testDaemon(root, named = false)
    budgetIsTheFiles(daemon)
    removeFile(file)
    let answer = daemon.reloadHostConfig()
    check answer.sourcePath == ""
    check answer.memoryBytes == 2'u64 * GiB
    check daemon.hostConfigReloads == 1'u64

for root in scratchRoots:
  try:
    removeDir(root)
  except CatchableError:
    discard
