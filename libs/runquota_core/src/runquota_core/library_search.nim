## Loading a shared library by its full path, and limiting the directories
## the Windows loader searches for this process (SEC-1026).
##
## On Windows a library named without a directory is looked for in a list of
## directories that, by default, ends with the process's current directory
## and every directory on the PATH. Neither is under the control of the
## account the daemon runs as, so RunQuota never names a library that way:
##
## * ``hardenLibrarySearch`` restricts the loader's default search to the
##   application's own directory and the system directory
##   (``SetDefaultDllDirectories``), and removes the current directory from
##   the legacy search order (``SetDllDirectoryW("")``). It runs when this
##   module is initialised, which is before any module that imports it loads
##   a library, and both executables import it first.
## * ``loadLibraryByPath`` loads a library only from a drive-qualified
##   absolute path, with ``LoadLibraryExW`` and
##   ``LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32``, so
##   the library's own dependencies are looked for beside it and in the
##   system directory only. Anything else is refused without a load.
##
## ``serviceProcess`` answers whether this process runs under a service
## account (LocalSystem, LocalService, NetworkService) or as a service
## (its token carries the ``SERVICE`` group). A process like that does not
## take a library path from its environment.
##
## On POSIX ``loadLibraryByPath`` is ``dlopen``, and the other calls answer
## what they mean there: nothing to harden, no system directory, no service
## token.
##
## The Windows calls are documented at
## https://learn.microsoft.com/windows/win32/api/libloaderapi/nf-libloaderapi-setdefaultdlldirectories
## https://learn.microsoft.com/windows/win32/api/libloaderapi/nf-libloaderapi-loadlibraryexw
## https://learn.microsoft.com/windows/win32/api/winbase/nf-winbase-setdlldirectoryw
## https://learn.microsoft.com/windows/win32/api/securitybaseapi/nf-securitybaseapi-checktokenmembership

import std/[dynlib, os, strutils]

type
  LibraryHost* = enum
    ## The platform whose library rules apply. A parameter rather than
    ## ``defined(windows)`` so the rules can be checked on any host.
    lhWindows, lhMacos, lhPosix

const currentLibraryHost* =
  when defined(windows): lhWindows
  elif defined(macosx): lhMacos
  else: lhPosix

proc isWindowsAbsolutePath*(path: string): bool =
  ## Whether ``path`` is drive-qualified and absolute: ``C:\...`` or
  ## ``C:/...``. A UNC path (``\\server\share``) names another machine's
  ## files and is not accepted; neither is ``C:name`` (relative to that
  ## drive's current directory) or ``\name`` (relative to the current drive).
  path.len >= 3 and path[0] in {'A'..'Z', 'a'..'z'} and path[1] == ':' and
    path[2] in {'\\', '/'}

proc isBareFileName*(path: string): bool =
  ## A file name with no directory part and no drive.
  path.len > 0 and path notin [".", ".."] and
    not path.contains({'\\', '/', ':'})

proc windowsJoin*(directory, name: string): string =
  ## ``directory`` and ``name`` joined with one backslash, whatever the host.
  var base = directory
  while base.len > 3 and base[^1] in {'\\', '/'}:
    base.setLen(base.len - 1)
  if base.len > 0 and base[^1] in {'\\', '/'}:
    base & name
  else:
    base & "\\" & name

when defined(windows):
  const
    LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR = 0x00000100'u32
    LOAD_LIBRARY_SEARCH_APPLICATION_DIR = 0x00000200'u32
    LOAD_LIBRARY_SEARCH_SYSTEM32 = 0x00000800'u32
    TOKEN_QUERY = 0x0008'u32
    MaxSidBytes = 68
    WinServiceSid = 12'i32
    WinLocalSystemSid = 22'i32
    WinLocalServiceSid = 23'i32
    WinNetworkServiceSid = 24'i32

  # kernel32 and advapi32 are KnownDLLs: the loader maps them from the
  # system directory whatever the search order says.
  proc setDefaultDllDirectories(flags: uint32): int32 {.
    stdcall, dynlib: "kernel32", importc: "SetDefaultDllDirectories".}
  proc setDllDirectoryW(path: WideCString): int32 {.
    stdcall, dynlib: "kernel32", importc: "SetDllDirectoryW".}
  proc loadLibraryExW(name: WideCString; file: pointer;
                      flags: uint32): pointer {.
    stdcall, dynlib: "kernel32", importc: "LoadLibraryExW".}
  proc getSystemDirectoryW(buffer: WideCString; size: uint32): uint32 {.
    stdcall, dynlib: "kernel32", importc: "GetSystemDirectoryW".}
  proc createWellKnownSid(kind: int32; domain: pointer; sid: pointer;
                          size: ptr uint32): int32 {.
    stdcall, dynlib: "advapi32", importc: "CreateWellKnownSid".}
  proc checkTokenMembership(token: pointer; sid: pointer;
                            isMember: ptr int32): int32 {.
    stdcall, dynlib: "advapi32", importc: "CheckTokenMembership".}

proc hardenLibrarySearch*(): bool {.discardable.} =
  ## Restricts this process's default library search to the application
  ## directory and the system directory, and drops the current directory
  ## from it. True when both calls succeeded; always true off Windows.
  ## Idempotent.
  when defined(windows):
    let defaults = setDefaultDllDirectories(
      LOAD_LIBRARY_SEARCH_APPLICATION_DIR or LOAD_LIBRARY_SEARCH_SYSTEM32) != 0
    let noCurrent = setDllDirectoryW(newWideCString("")) != 0
    defaults and noCurrent
  else:
    true

proc systemDirectory*(): string =
  ## The Windows system directory (``GetSystemDirectoryW``), or "" when it
  ## cannot be read and off Windows.
  when defined(windows):
    var buffer = newWideCString("", 300)
    let n = getSystemDirectoryW(buffer, 300)
    if n == 0 or n >= 300:
      return ""
    let text = $buffer
    if isWindowsAbsolutePath(text): text else: ""
  else:
    ""

proc applicationDirectory*(): string =
  ## The directory of this process's executable (``GetModuleFileNameW``
  ## through ``getAppFilename``), or "" when it is not an absolute path.
  let directory =
    try: getAppFilename().parentDir()
    except CatchableError: ""
  when defined(windows):
    if isWindowsAbsolutePath(directory): directory else: ""
  else:
    directory

proc serviceProcess*(): bool =
  ## Whether this process runs under a service account or as a service. If
  ## the token cannot be asked, the answer is true: the caller then takes
  ## nothing from the environment that it would not take from a service.
  ## Always false off Windows.
  when defined(windows):
    for kind in [WinServiceSid, WinLocalSystemSid, WinLocalServiceSid,
                 WinNetworkServiceSid]:
      var sid: array[MaxSidBytes, byte]
      var size = uint32(MaxSidBytes)
      if createWellKnownSid(kind, nil, addr sid[0], addr size) == 0:
        return true
      var member: int32 = 0
      if checkTokenMembership(nil, addr sid[0], addr member) == 0:
        return true
      if member != 0:
        return true
    false
  else:
    false

proc loadLibraryByPath*(path: string): LibHandle =
  ## Loads the library at ``path`` without a library search. On Windows a
  ## path that is not drive-qualified and absolute is refused (nil) without
  ## a load, and the library's dependencies are looked for in its own
  ## directory and the system directory only. Off Windows this is
  ## ``dlopen`` (``std/dynlib.loadLib``).
  when defined(windows):
    if not isWindowsAbsolutePath(path):
      return nil
    cast[LibHandle](loadLibraryExW(newWideCString(path), nil,
      LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR or LOAD_LIBRARY_SEARCH_SYSTEM32))
  else:
    loadLib(path)

when defined(windows):
  # Before any importer loads a library; see the module header.
  discard hardenLibrarySearch()
