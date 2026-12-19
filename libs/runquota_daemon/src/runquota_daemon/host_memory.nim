## This host's physical memory, on every platform RunQuota runs on.
##
## The built-in memory budget is a share of it (`defaultMemoryBudgetBytes` in
## `runquota_daemon/host_config`), so `defaultDaemonConfig` and `runquota
## config show` both need the number, and need the same number.

import runquota_host

when defined(windows):
  import runquota_host_windows
elif defined(macosx):
  import runquota_host_macos
elif defined(linux):
  import runquota_host_linux

proc memoryProcRoot*(scopeEnv, rootEnv: string): string =
  ## The procfs root host memory is read from: `/proc`, unless the endpoint
  ## scope is explicitly `private` (`RUNQUOTA_ENDPOINT_SCOPE=private`, one
  ## invocation's own daemon) and `RUNQUOTA_PROC_ROOT` names another. A
  ## POSITIVE SIGNAL ONLY: the host-wide daemon and the per-user shared
  ## daemon run in the host scope, and neither their memory budget nor
  ## their admission may be steered by whatever environment started them.
  ## Tests run private daemons and give them figures of their own this way.
  procRootFor(scopeEnv, rootEnv)

proc memoryProcRootFromEnvironment*(): string =
  ## `memoryProcRoot` of this process's environment.
  procRootFromEnvironment()

proc memoryCgroupFsFromEnvironment*(): string =
  ## The cgroup v2 filesystem the memory-fit rule reads placement leaves
  ## from: `/sys/fs/cgroup`, or `RUNQUOTA_CGROUP_FS_ROOT` in the private
  ## scope only (`runquota_host.cgroupFsRootFor`).
  cgroupFsRootFromEnvironment()

proc hostPhysicalMemoryBytes*(procRoot: string): uint64 =
  ## Total physical memory in bytes: `GlobalMemoryStatusEx` on Windows,
  ## `MemTotal` from `<procRoot>/meminfo` on Linux, `hw.memsize` on macOS.
  ## The root is the caller's (no default): the daemon passes the one it
  ## chose at start, so its budget and its samples read the same host.
  ## 0 when it cannot be read, which the budget turns into its fallback.
  when defined(windows):
    discard procRoot
    runquota_host_windows.totalMemory()
  elif defined(macosx):
    discard procRoot
    runquota_host_macos.totalMemory()
  elif defined(linux):
    runquota_host_linux.totalMemory(procRoot)
  else:
    discard procRoot
    0'u64
