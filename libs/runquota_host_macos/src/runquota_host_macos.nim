
import runquota_core
import runquota_host
import runquota_host_macos/types as macosTypes
import runquota_host_macos/process_telemetry
import runquota_host_macos/process_tracker

export macosTypes

const libraryName* = "runquota_host_macos"

proc libraryInfo*(): macosTypes.LibraryInfo =
  macosTypes.LibraryInfo(name: libraryName)

type
  VmPageCounts* = object
    ## The `host_statistics64(HOST_VM_INFO64)` counters the available-memory
    ## figure is made of, and the page size they count in. A plain record so
    ## the formula (`macosAvailableBytes`) is pure arithmetic, testable on
    ## every platform with numbers chosen to expose each way of getting it
    ## wrong; the sampler fills it from the kernel.
    freeCount*: uint64
      ## `free_count`: free pages, speculative ones INCLUDED.
    speculativeCount*: uint64
      ## `speculative_count`.
    externalCount*: uint64
      ## `external_page_count`: file-backed pageable pages, speculative ones
      ## included.
    purgeableCount*: uint64
      ## `purgeable_count`.
    inactiveCount*: uint64
      ## `inactive_count`: read, deliberately not counted.
    pageSize*: uint64
      ## `vm_kernel_page_size`.

proc macosAvailableBytes*(counts: VmPageCounts; totalBytes: uint64): uint64 =
  ## What the kernel can hand out without compressing or swapping anonymous
  ## memory: `free_count` minus `speculative_count`, plus
  ## `external_page_count` and `purgeable_count`, times the kernel's page
  ## size -- vm_stat's `Pages free` + `File-backed pages` + `Pages
  ## purgeable` (reprobuild-pm `spec/Build-Engine-And-Scheduler.md`
  ## § "Memory pressure feedback"). Never above `totalBytes`.
  ##
  ## SPECULATIVE PAGES ARE COUNTED TWICE BY THE KERNEL'S COUNTERS: XNU's
  ## `vm_stats` puts them in `free_count`, and `vm_page_speculate` also
  ## counts each one as a pageable external page, so they are in
  ## `external_page_count` too (xnu `osfmk/vm/vm_resident.c`). They are taken
  ## out of `free_count` and counted once, among the file-backed pages.
  ## Inactive pages are not counted: many are anonymous, and reclaiming them
  ## means compression or swap.
  let free = counts.freeCount - min(counts.freeCount, counts.speculativeCount)
  let pages = free + counts.externalCount + counts.purgeableCount
  if counts.pageSize > 0'u64 and pages > high(uint64) div counts.pageSize:
    return totalBytes
  min(totalBytes, pages * counts.pageSize)

when defined(macosx):
  # host_statistics64(HOST_VM_INFO64): <mach/host_info.h>, <mach/vm_statistics.h>
  # (https://developer.apple.com/documentation/kernel/1502863-host_statistics64).
  # Only the fields read here are declared; the C struct is the header's.
  type
    MachPort = cuint
    VmStatistics64 {.importc: "vm_statistics64_data_t",
                     header: "<mach/mach.h>", bycopy.} = object
      free_count {.importc: "free_count".}: cuint
      speculative_count {.importc: "speculative_count".}: cuint
      external_page_count {.importc: "external_page_count".}: cuint
      purgeable_count {.importc: "purgeable_count".}: cuint
      inactive_count {.importc: "inactive_count".}: cuint
        ## Declared, deliberately not counted (see `sampleMacosAvailableMemory`).

  proc mach_host_self(): MachPort {.importc, header: "<mach/mach.h>".}
  proc host_statistics64(host: MachPort; flavor: cint; info: pointer;
                         count: ptr cuint): cint
    {.importc, header: "<mach/mach.h>".}
  var
    hostVmInfo64 {.importc: "HOST_VM_INFO64", header: "<mach/mach.h>".}: cint
    hostVmInfo64Count {.importc: "HOST_VM_INFO64_COUNT",
                        header: "<mach/mach.h>".}: cuint
    vmKernelPageSize {.importc: "vm_kernel_page_size",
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
    ## the 2026-11-28 amendment): `macosAvailableBytes` of one
    ## `host_statistics64(HOST_VM_INFO64)` call and the kernel's page size.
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
    let available = macosAvailableBytes(VmPageCounts(
      freeCount: uint64(stats.free_count),
      speculativeCount: uint64(stats.speculative_count),
      externalCount: uint64(stats.external_page_count),
      purgeableCount: uint64(stats.purgeable_count),
      inactiveCount: uint64(stats.inactive_count),
      pageSize: uint64(vmKernelPageSize)), total)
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
  process_telemetry.liveMacosTreeMember,
  process_telemetry.macosOwnProcessesSince,
  process_telemetry.macosGroupHasStoppedMember,
  process_telemetry.macosEnvironmentListHas,
  process_tracker
