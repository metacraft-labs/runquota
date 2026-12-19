import std/os

import runquota_core
import runquota_host/types

export types

proc procRootFor*(scopeEnv, rootEnv: string): string =
  ## The procfs root RunQuota reads this host from -- host memory, and the
  ## process trees a launcher measures: `/proc`, unless the endpoint scope
  ## is explicitly `private` (`RUNQUOTA_ENDPOINT_SCOPE=private`, one
  ## invocation's own daemon and clients) and `RUNQUOTA_PROC_ROOT` names
  ## another. A POSITIVE SIGNAL ONLY: the host-wide daemon and the per-user
  ## shared daemon, and the launchers that talk to them, run in the host
  ## scope, and nothing they measure or admit may be steered by whatever
  ## environment started them. Tests run private daemons and give them
  ## figures of their own this way.
  if scopeEnv == "private" and rootEnv.len > 0: rootEnv else: "/proc"

proc procRootFromEnvironment*(): string =
  ## `procRootFor` of this process's environment. Read once by each caller
  ## (a daemon at start, a launcher per launch), and passed down.
  procRootFor(getEnv("RUNQUOTA_ENDPOINT_SCOPE", ""),
    getEnv("RUNQUOTA_PROC_ROOT", ""))

proc cgroupFsRootFor*(scopeEnv, rootEnv: string): string =
  ## The cgroup v2 filesystem the daemon reads a placement leaf's
  ## `memory.current` from: `/sys/fs/cgroup`, unless the endpoint scope is
  ## explicitly `private` and `RUNQUOTA_CGROUP_FS_ROOT` names another. The
  ## same positive signal as `procRootFor`, for the same reason: a daemon
  ## that serves the host reads the host's own figures.
  if scopeEnv == "private" and rootEnv.len > 0: rootEnv else: "/sys/fs/cgroup"

proc cgroupFsRootFromEnvironment*(): string =
  ## `cgroupFsRootFor` of this process's environment, read once at start.
  cgroupFsRootFor(getEnv("RUNQUOTA_ENDPOINT_SCOPE", ""),
    getEnv("RUNQUOTA_CGROUP_FS_ROOT", ""))

const libraryName* = "runquota_host"

proc libraryInfo*(): LibraryInfo =
  LibraryInfo(name: libraryName)

proc unavailablePressureSample*(source: string; required = false;
                                detail = ""): HostMemoryPressureSample =
  HostMemoryPressureSample(
    level: pressureUnavailable,
    available: false,
    required: required,
    source: source,
    diagnostic: diagnostic(diagUnavailable, "host memory pressure unavailable", detail)
  )

proc lowPressureSample*(source: string; required = false): HostMemoryPressureSample =
  HostMemoryPressureSample(
    level: pressureLow,
    available: true,
    required: required,
    source: source,
    diagnostic: okDiagnostic()
  )

proc unavailableMemorySample*(source, detail: string): HostAvailableMemorySample =
  ## A `HostAvailableMemorySample` that could not be taken: every figure 0.
  HostAvailableMemorySample(ok: false, source: source, detail: detail)

proc unavailableProcessTreeTelemetrySample*(source: string; rootProcessId: uint64;
                                            detail = ""): HostProcessTreeTelemetrySample =
  HostProcessTreeTelemetrySample(
    rootProcessId: rootProcessId,
    rootAlive: false,
    processCount: 0'u32,
    residentMemoryBytes: 0'u64,
    cpuTimeMicros: 0'u64,
    source: source,
    diagnostic: diagnostic(diagUnavailable,
        "host process telemetry unavailable", detail)
  )
