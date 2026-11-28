
import runquota_core
import runquota_host
import runquota_host_macos/types as macosTypes
import runquota_host_macos/process_telemetry
import runquota_host_macos/process_tracker

export macosTypes

const libraryName* = "runquota_host_macos"

proc libraryInfo*(): macosTypes.LibraryInfo =
  macosTypes.LibraryInfo(name: libraryName)

when defined(macosx):
  # host_statistics64(HOST_VM_INFO64): <mach/host_info.h>, <mach/vm_statistics.h>
  # (https://developer.apple.com/documentation/kernel/1502863-host_statistics64).
  # Only the fields read here are declared; the C struct is the header's.
  type
    MachPort = cuint
    VmStatistics64 {.importc: "vm_statistics64_data_t",
                     header: "<mach/mach.h>", bycopy.} = object
      free_count {.importc: "free_count".}: cuint
      inactive_count {.importc: "inactive_count".}: cuint
      purgeable_count {.importc: "purgeable_count".}: cuint

  proc mach_host_self(): MachPort {.importc, header: "<mach/mach.h>".}
  proc host_statistics64(host: MachPort; flavor: cint; info: pointer;
                         count: ptr cuint): cint
    {.importc, header: "<mach/mach.h>".}
  var
    hostVmInfo64 {.importc: "HOST_VM_INFO64", header: "<mach/mach.h>".}: cint
    hostVmInfo64Count {.importc: "HOST_VM_INFO64_COUNT",
                        header: "<mach/mach.h>".}: cuint
    vmPageSize {.importc: "vm_page_size",
                 header: "<mach/vm_page_size.h>".}: csize_t

  # `mach_host_self` hands out a send right each time it is called; one
  # taken at load and kept is the host port for the process's life, so the
  # sampler does not leak a right per sample.
  let machHost = mach_host_self()

  proc sysctlbyname(name: cstring; oldp: pointer; oldlenp: ptr csize_t;
                    newp: pointer; newlen: csize_t): cint
    {.importc: "sysctlbyname", header: "<sys/sysctl.h>".}

  proc totalMemory*(): uint64 =
    ## Physical memory, from `hw.memsize`; 0 when it cannot be read. The same
    ## name and contract as `runquota_host_linux.totalMemory` and
    ## `runquota_host_windows.totalMemory`, so a caller picks the backend by
    ## platform and nothing else.
    var value: uint64 = 0
    var size = csize_t(sizeof(value))
    if sysctlbyname("hw.memsize", addr value, addr size, nil, 0) != 0:
      return 0'u64
    value

  proc sampleMacosAvailableMemory*(): HostAvailableMemorySample =
    ## The memory-heavy grant's one sample on macOS (reprobuild-pm
    ## `spec/Build-Engine-And-Scheduler.md` § "Memory pressure feedback",
    ## the 2026-11-28 amendment): the free, inactive and purgeable pages of
    ## one `host_statistics64(HOST_VM_INFO64)` call, times the VM page size.
    ## It replaces the `/usr/bin/memory_pressure -Q` process the daemon
    ## started for every sample: a call into the kernel, no process, no
    ## pipe, nothing for a concurrent spawn on another thread to inherit.
    const source = "macos-host-statistics"
    let total = totalMemory()
    if total == 0'u64:
      return unavailableMemorySample(source, "hw.memsize could not be read")
    var stats: VmStatistics64
    var count = hostVmInfo64Count
    let kr = host_statistics64(machHost, hostVmInfo64, addr stats, addr count)
    if kr != 0:
      return unavailableMemorySample(source,
        "host_statistics64(HOST_VM_INFO64) failed: kern_return_t " & $kr)
    let page = uint64(vmPageSize)
    let pages = uint64(stats.free_count) + uint64(stats.inactive_count) +
      uint64(stats.purgeable_count)
    let available = min(total, pages * page)
    HostAvailableMemorySample(ok: true, source: source, totalBytes: total,
      availableBytes: available, baseAvailableBytes: available,
      reclaimableCacheBytes: 0'u64)
else:
  proc totalMemory*(): uint64 = 0'u64

  proc sampleMacosAvailableMemory*(): HostAvailableMemorySample =
    unavailableMemorySample("macos-host-statistics",
      "backend is only active on macOS")

proc sampleMacosProcessTreeTelemetry*(rootProcessId: uint64): HostProcessTreeTelemetrySample =
  sampleMacosProcessTreeTelemetryNative(rootProcessId)

export process_telemetry.readMacosProcessDiskIo,
  process_telemetry.MacosTreeMember, process_telemetry.macosTreeMembers,
  process_telemetry.stillMacosTreeMember,
  process_telemetry.readMacosProcessFootprint,
  process_telemetry.readMacosTreeMember,
  process_tracker
