## A DAEMON WHOSE LEASE-FILE DIRECTORY DOES NOT EXIST STILL GRANTS, AND DOES
## NOT CREATE THAT DIRECTORY.
##
## The case this is for: on Windows a daemon on a pipe named outright (the
## host-wide `\\.\pipe\runquota\runquotad`) keeps its lease file in the host
## state directory, `C:\ProgramData\runquota`. Only the install step creates
## that directory, with its owner and DACL decided there: a daemon that
## created it would give it the owner and ACL of whichever account started
## a daemon first (`docs/database.md`, "the directory ... must exist before
## the daemon starts"). On a host that was never provisioned, such as a CI
## runner that starts its own daemon, the directory is absent. The lease
## file then has no place, and the daemon must run without one, as it did
## before the lease file existed. It must not refuse every grant over a file
## it was never meant to be able to create.
##
## THE CASES:
##
## * nothing at the directory's path: the lease file is off, the reason
##   names the directory, a request is granted, and the directory still does
##   not exist afterwards;
## * CONTROL: the directory exists, so the file is created and recording.
##   Without this the first case could pass because no lease file is ever
##   made;
## * NEGATIVE CONTROL: a regular FILE stands where the directory should be.
##   That is not an unprovisioned host. The file cannot be read or created
##   there, and the daemon keeps the rule that it grants nothing it cannot
##   record.
##
## WINDOWS: the endpoint is a pipe named outright and the directory is the
## host identity file's directory, which is the production layout. POSIX: the
## endpoint is a socket path in that directory, because a POSIX daemon keeps
## its file beside its socket. Both reach the same decision in
## `startLeaseFile`.
##
## No mocks: the daemon's own procedures on a daemon built by `initDaemon`,
## with the CPU pressure and the free memory read from scratch files.

import std/[os, strutils, tables, unittest]

import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_ipc
import runquota_persistence/crash_recovery

const GiB = 1024'u64 * 1024'u64 * 1024'u64

proc endpointIn(directory, name: string): Endpoint =
  when defined(windows):
    namedPipeEndpoint(r"\\.\pipe\" & name)
  else:
    unixEndpoint(directory / (name & ".sock"))

proc testDaemon(root, stateDirectory, name: string): RunQuotaDaemon =
  writeFile(root / "runquotad.toml",
    "schema = \"runquota.host-config.v1\"\n")
  writeFile(root / "cpu",
    "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
  var config = defaultDaemonConfig(endpointIn(stateDirectory, name))
  config.hostIdentityFilePath = stateDirectory / "host-id"
  config.cpuSlots = milliCpu(8000)
  config.memoryBytes = bytes(64'u64 * GiB)
  config.builtinCpuSlots = milliCpu(8000)
  config.builtinMemoryBytes = bytes(64'u64 * GiB)
  config.estimateDbPath = root / "estimates.db"
  config.observationDbPath = root / "observations.db"
  config.hostConfigPath = root / "runquotad.toml"
  config.writeStatsDisabled = true
  config.resolveBudget(readHostConfig(config.hostConfigPath))
  config.cpuPressureFile = root / "cpu"
  config.loadFile = root / "load"
  # Memory of its own too: the host's free memory must not decide whether a
  # lease is granted here. 128 GiB, all of it available.
  createDir(root / "proc")
  writeFile(root / "proc" / "meminfo",
    "MemTotal:       " & $(128'u64 * 1024 * 1024) & " kB\n" &
    "MemFree:        " & $(128'u64 * 1024 * 1024) & " kB\n" &
    "MemAvailable:   " & $(128'u64 * 1024 * 1024) & " kB\n")
  config.procRoot = root / "proc"
  result = initDaemon(config)
  result.sessions[1'u64] = SessionRow(id: sessionId(1'u64), name: "s",
    peer: PeerIdentity(kind: peerIdentityUser, processId: 4242'u64,
      userId: 1001'u64, groupId: 1001'u64))

proc offer(daemon: var RunQuotaDaemon): uint64 =
  let lease = daemon.createQueuedLease(sessionId(1'u64),
    daemon.nextLeaseId, "job", "",
    resourceVector(milliCpu(1000), bytes(GiB)), priorityNormal,
    leasePurposeWork)
  discard daemon.tryPromoteQueued()
  lease.id.value

proc scratchRoot(tag: string): string =
  result = getTempDir() / ("rq-lease-dir-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(result)
  createDir(result)

suite "a lease file whose directory is missing":
  test "nothing at the directory's path: no lease file, and grants go on":
    let root = scratchRoot("missing")
    defer: removeDir(root)
    let state = root / "unprovisioned"
    var daemon = testDaemon(root, state, "rq-missing")
    daemon.startLeaseFile()
    check daemon.leaseFile.state == lfsOff
    check not daemon.leaseFile.refusesGrants
    check state in daemon.leaseFile.reason
    check state in daemon.leaseFileReport()
    let id = daemon.offer()
    check daemon.leases[id].state == leaseStateGranted
    check not dirExists(state)
    check not fileExists(state)

  test "CONTROL: the directory exists, so the file is created and records":
    let root = scratchRoot("present")
    defer: removeDir(root)
    let state = root / "provisioned"
    createDir(state)
    var daemon = testDaemon(root, state, "rq-present")
    daemon.startLeaseFile()
    check daemon.leaseFile.state == lfsOpen
    check fileExists(daemon.leaseFile.path)
    check daemon.leaseFile.path.parentDir == state
    let id = daemon.offer()
    check daemon.leases[id].state == leaseStateGranted
    daemon.leaseFile.close()

  test "NEGATIVE CONTROL: a file in the directory's place still stops grants":
    let root = scratchRoot("blocked")
    defer: removeDir(root)
    let state = root / "blocked"
    writeFile(state, "not a directory\n")
    var daemon = testDaemon(root, state, "rq-blocked")
    daemon.startLeaseFile()
    # Refused (the path cannot be read as a file) or unavailable (the file
    # cannot be created there): either way, never the unprovisioned `off`.
    check daemon.leaseFile.state in {lfsRefused, lfsUnavailable}
    check daemon.leaseFile.refusesGrants
    let id = daemon.offer()
    check daemon.leases[id].state == leaseStateQueued
