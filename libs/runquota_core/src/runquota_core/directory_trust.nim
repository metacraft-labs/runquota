## Whether a Windows directory, and every directory above it, can be changed
## only by the operating system's own principals.
##
## A library loaded from a directory is only as trustworthy as the set of
## accounts that can put a file there. An installation directory that lets
## an ordinary user CREATE a file, even one that does not let them modify the
## executables already in it, lets that user add a library beside them. So
## a directory is TRUSTED here only when it and every parent up to and
## including the volume root satisfy these rules:
##
## * it is a directory itself, not a reparse point (a junction or a symbolic
##   link). A link's own owner and DACL say nothing about the directory it
##   leads to, nor about that directory's parents, which are not in the chain;
## * its owner is LocalSystem, BUILTIN\Administrators or TrustedInstaller;
## * no Allow entry in its DACL grants a right that changes what the
##   directory holds or who may change it -- create a file
##   (``FILE_ADD_FILE``), create a subdirectory (``FILE_ADD_SUBDIRECTORY``),
##   delete a child (``FILE_DELETE_CHILD``), change its attributes
##   (``FILE_WRITE_ATTRIBUTES``, ``FILE_WRITE_EA``), ``DELETE``,
##   ``WRITE_DAC``, ``WRITE_OWNER``, or the generic rights that include them
##   -- to any other principal. The one exception is an inherit-only entry for
##   CREATOR OWNER: it never applies to the directory itself, only to what
##   its (trusted) creators make below it.
##
## A NULL DACL grants everything to everyone and fails. An Allow entry whose
## principal cannot be read (object and callback entries) fails if it grants
## any of those rights. Deny entries are ignored: they can only narrow access,
## and trust here never depends on one.
##
## THE VOLUME ROOT IS PART OF THE CHAIN. On a stock Windows installation
## ``C:\`` grants Authenticated Users the right to create subdirectories, so
## every directory on ``C:`` fails, ``C:\Program Files\...`` included. That is
## intended: the caller treats an untrusted directory as "do not load from
## here", and the library it falls back from is the system's own.
##
## ``directoryTrustRefusal`` is the rule as a pure function of a directory's
## security information, so it is checked on every host;
## ``readDirectorySecurity`` reads that information on Windows, from the
## object at the path itself: it opens a link instead of following it.
##
## https://learn.microsoft.com/windows/win32/api/aclapi/nf-aclapi-getsecurityinfo
## https://learn.microsoft.com/windows/win32/fileio/reparse-points-and-file-operations
## https://learn.microsoft.com/windows/win32/fileio/file-access-rights-constants
## https://learn.microsoft.com/windows/win32/secauthz/well-known-sids

import std/strutils

type
  AceKind* = enum
    akAllow
      ## ``ACCESS_ALLOWED_ACE_TYPE``: the principal is known.
    akDeny
      ## ``ACCESS_DENIED_ACE_TYPE`` and the other deny types.
    akOpaqueAllow
      ## An Allow entry whose principal is not read: object and callback
      ## Allow entries.
    akOther
      ## Not produced by ``readDirectorySecurity``, which reads every entry
      ## it does not name as ``akOpaqueAllow``; kept for callers that build
      ## the list themselves.

  AceEntry* = object
    kind*: AceKind
    flags*: uint8
      ## The ACE header's ``AceFlags``.
    mask*: uint32
    sid*: string
      ## The principal as ``S-1-...``; "" for ``akOpaqueAllow``.

  DirectorySecurity* = object
    readable*: bool
      ## False when the information could not be read; ``error`` says why.
    error*: string
    reparsePoint*: bool
      ## A junction, a symbolic link or another reparse point: the owner and
      ## the entries are the link's own, not those of what it leads to.
    ownerSid*: string
    hasDacl*: bool
      ## False for a NULL DACL, which grants everything to everyone.
    aces*: seq[AceEntry]

  DirectorySecurityReader* = proc (path: string): DirectorySecurity {.
    gcsafe, raises: [].}

const
  SidLocalSystem* = "S-1-5-18"
  SidAdministrators* = "S-1-5-32-544"
  # ``NT SERVICE\TrustedInstaller``, the owner of Windows' own files. The same
  # on every host: a service's SID is computed from its name (``sc.exe showsid
  # TrustedInstaller`` prints it).
  SidTrustedInstaller* =
    "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"
  SidCreatorOwner* = "S-1-3-0"
  trustedPrincipals* = [SidLocalSystem, SidAdministrators, SidTrustedInstaller]

  InheritOnlyAce* = 0x08'u8

  FileAddFile = 0x0002'u32 ## also FILE_WRITE_DATA
  FileAddSubdirectory = 0x0004'u32 ## also FILE_APPEND_DATA
  FileWriteEa = 0x0010'u32
  FileDeleteChild = 0x0040'u32
  FileWriteAttributes = 0x0100'u32
  DeleteRight = 0x0001_0000'u32
  WriteDac = 0x0004_0000'u32
  WriteOwner = 0x0008_0000'u32
  MaximumAllowed = 0x0200_0000'u32
  GenericAll = 0x1000_0000'u32
  GenericWrite = 0x4000_0000'u32
  directoryChangeRights* = FileAddFile or FileAddSubdirectory or
    FileDeleteChild or DeleteRight or WriteDac or WriteOwner or
    MaximumAllowed or GenericAll or GenericWrite or FileWriteEa or
    FileWriteAttributes
    ## The rights that let a principal change what a directory holds, or who
    ## may change it.

proc directoryTrustRefusal*(security: DirectorySecurity): string =
  ## "" when only trusted principals can change the directory; otherwise why
  ## not, in one phrase.
  if not security.readable:
    return "its security cannot be read (" & security.error & ")"
  if security.reparsePoint:
    return "it is a reparse point (a junction or symbolic link)"
  if security.ownerSid notin trustedPrincipals:
    return "it is owned by " & security.ownerSid
  if not security.hasDacl:
    return "it has no DACL"
  for ace in security.aces:
    let grants = (ace.mask and directoryChangeRights) != 0
    case ace.kind
    of akAllow:
      if not grants or ace.sid in trustedPrincipals:
        continue
      if ace.sid == SidCreatorOwner and (ace.flags and InheritOnlyAce) != 0:
        continue
      return "it lets " & ace.sid & " change it (access mask 0x" &
        toHex(ace.mask, 8) & ")"
    of akOpaqueAllow:
      if grants:
        return "an object or callback entry lets an unread principal " &
          "change it (access mask 0x" & toHex(ace.mask, 8) & ")"
    of akDeny, akOther:
      discard
  ""

proc windowsDirectoryChain*(directory: string): seq[string] =
  ## ``directory`` and each parent up to and including the drive root, for a
  ## drive-qualified path (``C:\a\b`` gives ``C:\a\b``, ``C:\a``, ``C:\``).
  ## Empty for anything else. Pure string work, the same on every host.
  if directory.len < 3 or directory[0] notin {'A'..'Z', 'a'..'z'} or
      directory[1] != ':' or directory[2] notin {'\\', '/'}:
    return @[]
  var parts: seq[string] = @[]
  for part in directory[3 .. ^1].split({'\\', '/'}):
    if part.len == 0 or part == ".":
      continue
    if part == "..":
      # A path that climbs is not what an executable's directory looks
      # like; refuse it rather than guess.
      return @[]
    parts.add(part)
  let root = directory[0 .. 1] & "\\"
  for depth in countdown(parts.len, 0):
    result.add(root & parts[0 ..< depth].join("\\"))

proc directoryChainRefusal*(directory: string;
                            read: DirectorySecurityReader): string =
  ## "" when ``directory`` and every parent up to the volume root are
  ## trusted; otherwise the first one that is not, and why.
  let chain = windowsDirectoryChain(directory)
  if chain.len == 0:
    return directory & " is not a drive-qualified absolute path"
  for path in chain:
    let refusal = directoryTrustRefusal(read(path))
    if refusal.len > 0:
      return path & ": " & refusal
  ""

when defined(windows):
  from std/winlean import BY_HANDLE_FILE_INFORMATION, DWORD, Handle,
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS,
    FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_DELETE, FILE_SHARE_READ,
    FILE_SHARE_WRITE, INVALID_HANDLE_VALUE, OPEN_EXISTING, closeHandle,
    createFileW, getFileInformationByHandle, getLastError

  const
    READ_CONTROL = 0x0002_0000'i32
    FILE_READ_ATTRIBUTES = 0x0080'i32
    SE_FILE_OBJECT = 1'i32
    ErrorFileNotFound = 2'i32
    ErrorPathNotFound = 3'i32
    OWNER_SECURITY_INFORMATION = 0x1'u32
    DACL_SECURITY_INFORMATION = 0x4'u32

  type
    AclHeader = object
      revision: uint8
      sbz1: uint8
      size: uint16
      count: uint16
      sbz2: uint16
    AceHeader = object
      kind: uint8
      flags: uint8
      size: uint16
    BasicAce = object
      ## ``ACCESS_ALLOWED_ACE`` / ``ACCESS_DENIED_ACE``: the SID starts
      ## right after the mask.
      header: AceHeader
      mask: uint32
      sidStart: uint32

  # advapi32 and kernel32 are KnownDLLs.
  proc getSecurityInfo(handle: Handle; kind: int32; info: uint32;
                       owner: ptr pointer; group: ptr pointer;
                       dacl: ptr pointer; sacl: ptr pointer;
                       descriptor: ptr pointer): uint32 {.
    stdcall, dynlib: "advapi32", importc: "GetSecurityInfo".}
  proc convertSidToStringSidW(sid: pointer; text: ptr WideCString): int32 {.
    stdcall, dynlib: "advapi32", importc: "ConvertSidToStringSidW".}
  proc getAce(acl: pointer; index: uint32; ace: ptr pointer): int32 {.
    stdcall, dynlib: "advapi32", importc: "GetAce".}
  proc localFree(memory: pointer): pointer {.
    stdcall, dynlib: "kernel32", importc: "LocalFree".}

  proc sidText(sid: pointer): string =
    var text: WideCString = nil
    if sid.isNil or convertSidToStringSidW(sid, addr text) == 0:
      return ""
    result = $text
    discard localFree(cast[pointer](text))

  proc readDirectorySecurity*(path: string): DirectorySecurity {.
      gcsafe, raises: [].} =
    ## The owner and DACL of ``path`` itself. ``GetNamedSecurityInfoW``, which
    ## takes a path, would follow a link and answer for its target.
    ## ``FILE_FLAG_OPEN_REPARSE_POINT`` opens the link, and one handle gives
    ## the attributes and the security, so both describe the same object.
    ## ``FILE_FLAG_BACKUP_SEMANTICS`` is what lets ``CreateFileW`` open a
    ## directory at all. The access asked for is what the two questions need:
    ## ``READ_CONTROL`` for the owner and the DACL, ``FILE_READ_ATTRIBUTES``
    ## for the attributes.
    let handle = createFileW(newWideCString(path),
      READ_CONTROL or FILE_READ_ATTRIBUTES,
      FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
      OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS or FILE_FLAG_OPEN_REPARSE_POINT,
      Handle(0))
    if handle == INVALID_HANDLE_VALUE:
      let code = getLastError()
      return DirectorySecurity(readable: false, error:
        (if code in [ErrorFileNotFound, ErrorPathNotFound]: "it does not exist"
        else: "CreateFileW error " & $code))
    defer:
      discard closeHandle(handle)
    var info: BY_HANDLE_FILE_INFORMATION
    if getFileInformationByHandle(handle, addr info) == 0:
      return DirectorySecurity(readable: false,
        error: "GetFileInformationByHandle error " & $getLastError())
    result.reparsePoint =
      (info.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT) != 0
    var owner, dacl, descriptor: pointer
    let status = getSecurityInfo(handle, SE_FILE_OBJECT,
      OWNER_SECURITY_INFORMATION or DACL_SECURITY_INFORMATION,
      addr owner, nil, addr dacl, nil, addr descriptor)
    if status != 0:
      return DirectorySecurity(readable: false,
        error: "GetSecurityInfo error " & $status)
    defer:
      discard localFree(descriptor)
    result.ownerSid = sidText(owner)
    if result.ownerSid.len == 0:
      return DirectorySecurity(readable: false, error: "unreadable owner")
    result.readable = true
    result.hasDacl = not dacl.isNil
    if dacl.isNil:
      return
    let count = cast[ptr AclHeader](dacl).count
    for index in 0'u32 ..< uint32(count):
      var raw: pointer
      if getAce(dacl, index, addr raw) == 0 or raw.isNil:
        return DirectorySecurity(readable: false, error: "unreadable ACE")
      let header = cast[ptr AceHeader](raw)
      var entry = AceEntry(flags: header.flags,
        mask: cast[ptr BasicAce](raw).mask)
      case header.kind
      of 0'u8: # ACCESS_ALLOWED_ACE_TYPE
        entry.kind = akAllow
        entry.sid = sidText(addr cast[ptr BasicAce](raw).sidStart)
        if entry.sid.len == 0:
          entry.kind = akOpaqueAllow
      of 1'u8, 6'u8, 10'u8, 12'u8: # the deny types
        entry.kind = akDeny
      else:
        # Object and callback Allow entries, and any type not named above:
        # judged by their rights alone.
        entry.kind = akOpaqueAllow
      result.aces.add(entry)
