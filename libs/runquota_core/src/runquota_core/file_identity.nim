## The identity of a file on disk, as the SQLite connection pool compares it.
##
## A pooled connection is reused only while the file its path names is still
## the file it was opened on, and still writable as it was then. Anything else
## -- the file deleted, replaced by another file of the same name, or made
## read-only -- closes the connection and opens a new one on the file the path
## names now, as a process opening the path afresh would. An identity that is
## not known never matches, so where it cannot be read every call opens a new
## connection: slow, but never wrong.
##
## POSIX. ``stat`` gives the device and inode, and ``access(W_OK)`` whether
## this process may write the file.
##
## WINDOWS. The path is opened for identity only, and the handle is closed at
## once. It is opened with share mode read, write AND delete, so it never
## blocks SQLite: not its reads and writes, and not its deletes and renames of
## the store's files. The identity is the volume serial number and the 128-bit
## file id (``GetFileInformationByHandleEx(FileIdInfo)``): ReFS file ids are
## 128 bits wide, and on NTFS the id carries a sequence number, so a file that
## reuses a deleted file's index at once still has a different id. A volume
## that does not report stable file ids (``FILE_SUPPORTS_OPEN_BY_FILE_ID``:
## FAT and exFAT derive the index from the directory entry, so a replacement
## can take the old index at once) gives no identity. Whether the file is
## writable is answered by the open itself: it asks for write access too, and
## if that is denied -- the read-only attribute, or an access control entry --
## the file is opened again for its attributes only and is known but not
## writable. Any other failure (a sharing violation, a write-protected
## volume, a missing file) gives no identity.
##
## THE COST OF ASKING FOR WRITE ACCESS. The open writes nothing and changes no
## timestamp, and it never meets a sharing violation from SQLite, whose
## handles share read and write. But a process that holds the store without
## sharing write (some backup or sync tools) makes it fail for that moment
## (no identity, one extra reopen); some antivirus filters scan a file when a
## handle opened for write is closed; and on an SMB share a write open breaks
## other clients' read leases. An attributes-only open plus an access check
## would avoid those, at the price of reimplementing Windows' access
## decision; the write open asks Windows directly.
##
## The decision is a pure function of what the system calls returned
## (``identityFromWindowsProbe``), so its rules are tested on every platform;
## only the calls themselves are Windows-only.

when defined(posix):
  import std/posix
when defined(windows):
  import std/[widestrs, winlean]

type
  FileIdentity* = object
    known*: bool
    device*: uint64
      ## POSIX: ``st_dev``. Windows: the volume serial number.
    inode*: uint64
      ## POSIX: ``st_ino``. Windows: the low 64 bits of the file id.
    inodeHigh*: uint64
      ## Windows: the high 64 bits of the 128-bit file id. POSIX: 0.
    writable*: bool
      ## Whether this process may write the file now. A store made read-only
      ## while a connection is open would otherwise keep accepting writes
      ## through the handle opened earlier, where a process opening the path
      ## afresh fails -- and that failure is how a store that stopped
      ## accepting writes degrades.

  ProbeOpen* = enum
    ## How one ``CreateFileW`` of the identity probe ended.
    poNotTried
    poOpened
    poAccessDenied
    poOther

  WindowsProbe* = object
    ## What the Windows system calls returned for one path.
    writeOpen*: ProbeOpen
      ## The open asking for its attributes and write access.
    readOpen*: ProbeOpen
      ## The open asking for its attributes only, tried only when write
      ## access was denied.
    stableIds*: bool
      ## The volume reports ``FILE_SUPPORTS_OPEN_BY_FILE_ID``.
    haveId*: bool
      ## ``GetFileInformationByHandleEx(FileIdInfo)`` answered.
    volumeSerial*: uint64
    fileId*: array[16, uint8]

const
  FileShareRead* = 0x00000001'u32
  FileShareWrite* = 0x00000002'u32
  FileShareDelete* = 0x00000004'u32
  IdentityShareMode* = FileShareRead or FileShareWrite or FileShareDelete
    ## The share mode of the identity probe's handles: never in SQLite's way.
  FileReadAttributes* = 0x00000080'u32
  FileWriteData* = 0x00000002'u32
  FileSupportsOpenByFileId* = 0x01000000'u32

proc sameIdentity*(a, b: FileIdentity): bool =
  ## Whether a connection opened on ``b`` may serve a call that found ``a``:
  ## both known, the same file, and writable alike. Two unknown identities
  ## are never the same.
  a.known and b.known and a.device == b.device and a.inode == b.inode and
    a.inodeHigh == b.inodeHigh and a.writable == b.writable

proc identityFromWindowsProbe*(probe: WindowsProbe): FileIdentity =
  ## The identity the probe's results give (see the module header).
  var writable = false
  case probe.writeOpen
  of poOpened:
    writable = true
  of poAccessDenied:
    if probe.readOpen != poOpened:
      return FileIdentity(known: false)
    writable = false
  of poNotTried, poOther:
    return FileIdentity(known: false)
  if not probe.stableIds or not probe.haveId:
    return FileIdentity(known: false)
  var low, high: uint64
  for i in 0 ..< 8:
    low = low or (uint64(probe.fileId[i]) shl (8 * i))
    high = high or (uint64(probe.fileId[8 + i]) shl (8 * i))
  if low == 0 and high == 0:
    return FileIdentity(known: false) # no id is not an id
  FileIdentity(known: true, device: probe.volumeSerial, inode: low,
    inodeHigh: high, writable: writable)

when defined(windows):
  type
    FileIdInfoRecord {.pure.} = object
      ## ``FILE_ID_INFO``.
      volumeSerialNumber: uint64
      fileId: array[16, uint8]

  const
    FileIdInfoClass = 18'i32 ## ``FileIdInfo``
    ErrorAccessDenied = 5'i32

  proc getFileInformationByHandleEx(file: Handle; infoClass: int32;
      info: pointer; size: DWORD): WINBOOL {.stdcall, dynlib: "kernel32",
      importc: "GetFileInformationByHandleEx".}

  proc getVolumeInformationByHandleW(file: Handle; volumeName: WideCString;
      volumeNameSize: DWORD; serial: ptr DWORD; maxComponent: ptr DWORD;
      flags: ptr DWORD; fsName: WideCString; fsNameSize: DWORD): WINBOOL
      {.stdcall, dynlib: "kernel32", importc: "GetVolumeInformationByHandleW".}

  proc openForIdentity(path: WideCString; access: uint32): Handle =
    createFileW(path, DWORD(access), DWORD(IdentityShareMode), nil,
      DWORD(OPEN_EXISTING), 0, Handle(0))

  proc windowsProbe(path: string): WindowsProbe =
    let wide = newWideCString(path)
    var handle = openForIdentity(wide, FileReadAttributes or FileWriteData)
    if handle == INVALID_HANDLE_VALUE:
      result.writeOpen =
        if getLastError() == ErrorAccessDenied: poAccessDenied else: poOther
      if result.writeOpen != poAccessDenied:
        return
      handle = openForIdentity(wide, FileReadAttributes)
      if handle == INVALID_HANDLE_VALUE:
        result.readOpen = poOther
        return
      result.readOpen = poOpened
    else:
      result.writeOpen = poOpened
    try:
      var flags: DWORD = 0
      if getVolumeInformationByHandleW(handle, nil, 0, nil, nil, addr flags,
          nil, 0) != 0:
        result.stableIds = (uint32(flags) and FileSupportsOpenByFileId) != 0
      var info: FileIdInfoRecord
      if getFileInformationByHandleEx(handle, FileIdInfoClass, addr info,
          DWORD(sizeof(info))) != 0:
        result.haveId = true
        result.volumeSerial = info.volumeSerialNumber
        result.fileId = info.fileId
    finally:
      discard closeHandle(handle)

proc fileIdentity*(path: string): FileIdentity =
  ## The identity of the file ``path`` names now (see the module header).
  when defined(posix):
    var info: Stat
    if stat(cstring(path), info) == 0:
      return FileIdentity(known: true, device: uint64(info.st_dev),
        inode: uint64(info.st_ino),
        writable: access(cstring(path), W_OK) == 0)
    FileIdentity(known: false)
  elif defined(windows):
    identityFromWindowsProbe(windowsProbe(path))
  else:
    FileIdentity(known: false)
