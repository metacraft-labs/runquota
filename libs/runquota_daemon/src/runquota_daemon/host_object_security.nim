## The rule the host file and its folders are judged by on Windows, and the
## readers that give it what it judges.
##
## The rule: an object passes only when no account outside the caller's list
## of trusted ones can change it. It must not be a reparse point (its owner
## and DACL say nothing about what it leads to), its owner must be on the
## list, and no Allow entry may grant a right in ``hostObjectChangeRights`` to
## anybody else. An inherit-only entry for CREATOR OWNER is not counted. The
## list is the operating system's principals for the host's own file, and
## the reading account as well for a file that account named.
##
## The readers open the object itself (``FILE_FLAG_OPEN_REPARSE_POINT``) and
## read its owner, its DACL and its attributes through that one handle.

import std/strutils

import runquota_core/directory_trust

type
  HostObjectSecurity* = object
    ## What the rule judges: an object's owner and DACL, and whether it is a
    ## reparse point.
    security*: DirectorySecurity
    reparsePoint*: bool

  HostObjectReader* = proc (path: string): HostObjectSecurity {.
    gcsafe, raises: [].}

const
  hostObjectChangeRights* =
    0x0000_0002'u32 or # FILE_ADD_FILE, FILE_WRITE_DATA
    0x0000_0004'u32 or # FILE_ADD_SUBDIRECTORY, FILE_APPEND_DATA
    0x0000_0010'u32 or # FILE_WRITE_EA
    0x0000_0040'u32 or # FILE_DELETE_CHILD
    0x0000_0100'u32 or # FILE_WRITE_ATTRIBUTES
    0x0001_0000'u32 or # DELETE
    0x0004_0000'u32 or # WRITE_DAC
    0x0008_0000'u32 or # WRITE_OWNER
    0x0200_0000'u32 or # MAXIMUM_ALLOWED
    0x1000_0000'u32 or # GENERIC_ALL
    0x4000_0000'u32    # GENERIC_WRITE
    ## The rights that let a principal change an object or who may change it.

proc hostObject*(security: DirectorySecurity;
                 reparsePoint = false): HostObjectSecurity =
  HostObjectSecurity(security: security, reparsePoint: reparsePoint)

proc hostObjectRefusal*(found: HostObjectSecurity;
                        trusted: openArray[string]): string =
  ## "" when only the principals in ``trusted`` can change the object (a
  ## folder, or a file: the same rights write a file's data, append to it,
  ## delete it or change its DACL or owner); otherwise why not, in one phrase.
  let security = found.security
  if not security.readable:
    return "its security cannot be read (" & security.error & ")"
  if found.reparsePoint:
    return "it is a reparse point (a junction or symbolic link)"
  if security.ownerSid notin trusted:
    return "it is owned by " & security.ownerSid
  if not security.hasDacl:
    return "it has no DACL"
  for ace in security.aces:
    let grants = (ace.mask and hostObjectChangeRights) != 0
    case ace.kind
    of akAllow:
      if not grants or ace.sid in trusted:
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

when defined(windows):
  from std/winlean import BY_HANDLE_FILE_INFORMATION, Handle,
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS,
    FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_DELETE, FILE_SHARE_READ,
    FILE_SHARE_WRITE, INVALID_HANDLE_VALUE, OPEN_EXISTING, createFileW,
    getFileInformationByHandle, getLastError

  const
    ReadControl = 0x0002_0000'i32
    FileReadAttributes = 0x0000_0080'i32
    ErrorFileNotFound = 2'i32
    ErrorPathNotFound = 3'i32
    SeFileObject = 1'i32
    OwnerSecurityInformation = 0x1'u32
    DaclSecurityInformation = 0x4'u32
    TokenQuery = 0x0008'u32
    TokenUserClass = 1'i32

  type
    AclHeader {.pure.} = object
      revision, sbz1: uint8
      size, count, sbz2: uint16
    AceHeader {.pure.} = object
      kind, flags: uint8
      size: uint16
    BasicAce {.pure.} = object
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
  proc getCurrentProcess(): pointer {.
    stdcall, dynlib: "kernel32", importc: "GetCurrentProcess".}
  proc openProcessToken(process: pointer; access: uint32;
                        token: ptr pointer): int32 {.
    stdcall, dynlib: "advapi32", importc: "OpenProcessToken".}
  proc getTokenInformation(token: pointer; class: int32; info: pointer;
                           length: uint32; returned: ptr uint32): int32 {.
    stdcall, dynlib: "advapi32", importc: "GetTokenInformation".}
  proc closeAny(handle: pointer): int32 {.
    stdcall, dynlib: "kernel32", importc: "CloseHandle".}

  proc sidText(sid: pointer): string =
    var text: WideCString = nil
    if sid.isNil or convertSidToStringSidW(sid, addr text) == 0:
      return ""
    result = $text
    discard localFree(cast[pointer](text))

  proc processAccountSid*(): string {.gcsafe, raises: [].} =
    ## The SID of the account this process runs as (its token's user), as
    ## ``S-1-...``; "" when it cannot be read.
    var token: pointer
    if openProcessToken(getCurrentProcess(), TokenQuery, addr token) == 0:
      return ""
    defer:
      discard closeAny(token)
    var needed = 0'u32
    discard getTokenInformation(token, TokenUserClass, nil, 0, addr needed)
    if needed == 0 or needed > 4096:
      return ""
    var buffer = newSeq[byte](needed)
    if getTokenInformation(token, TokenUserClass, addr buffer[0], needed,
        addr needed) == 0:
      return ""
    # TOKEN_USER starts with a SID_AND_ATTRIBUTES whose first field is the
    # SID pointer.
    sidText(cast[ptr pointer](addr buffer[0])[])

  proc readHandleSecurity*(handle: Handle): HostObjectSecurity {.
      gcsafe, raises: [].} =
    ## The owner, DACL and reparse-point attribute of the object ``handle``
    ## is open on, read through that handle alone, so all three describe
    ## that one object. The caller opens it with ``READ_CONTROL`` and
    ## ``FILE_FLAG_OPEN_REPARSE_POINT`` (so a link is the object, not its
    ## target), and closes it: this never does.
    template unreadable(why: string): untyped =
      return hostObject(DirectorySecurity(readable: false, error: why))
    var info: BY_HANDLE_FILE_INFORMATION
    if getFileInformationByHandle(handle, addr info) == 0:
      unreadable("GetFileInformationByHandle error " & $getLastError())
    result.reparsePoint =
      (info.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT) != 0
    var owner, dacl, descriptor: pointer
    let status = getSecurityInfo(handle, SeFileObject,
      OwnerSecurityInformation or DaclSecurityInformation,
      addr owner, nil, addr dacl, nil, addr descriptor)
    if status != 0:
      unreadable("GetSecurityInfo error " & $status)
    defer:
      discard localFree(descriptor)
    var security = DirectorySecurity(ownerSid: sidText(owner))
    if security.ownerSid.len == 0:
      unreadable("unreadable owner")
    security.readable = true
    security.hasDacl = not dacl.isNil
    if not dacl.isNil:
      let count = cast[ptr AclHeader](dacl).count
      for index in 0'u32 ..< uint32(count):
        var raw: pointer
        if getAce(dacl, index, addr raw) == 0 or raw.isNil:
          unreadable("unreadable ACE")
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
        security.aces.add(entry)
    result.security = security

  proc readPathSecurity*(path: string): HostObjectSecurity {.
      gcsafe, raises: [].} =
    ## ``readHandleSecurity`` of ``path`` itself: a link is opened, never
    ## followed.
    # READ_CONTROL for the owner and DACL; FILE_READ_ATTRIBUTES for the
    # attributes, read through the same handle.
    let handle = createFileW(newWideCString(path),
      ReadControl or FileReadAttributes,
      FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
      OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS or FILE_FLAG_OPEN_REPARSE_POINT,
      Handle(0))
    if handle == INVALID_HANDLE_VALUE:
      let code = getLastError()
      return hostObject(DirectorySecurity(readable: false, error:
        (if code in [ErrorFileNotFound, ErrorPathNotFound]: "it does not exist"
        else: "it cannot be opened (error " & $code & ")")))
    result = readHandleSecurity(handle)
    discard closeAny(cast[pointer](handle))
