## A named pipe that belongs to an account no RunQuota client trusts, for the
## tests of the client's owner check.
##
## WHY A PRIVILEGE. Windows lets a process name any owner it likes for a new
## object only while `SeRestorePrivilege` is switched on in its token.
## Otherwise the owner must be the account itself, or a group its token marks
## as a possible owner, and `CreateNamedPipeW` fails with
## `ERROR_INVALID_OWNER` (1307). An elevated administrator HOLDS the
## privilege, but it is switched off until the process asks for it.
## https://learn.microsoft.com/windows/win32/secauthz/privilege-constants
##
## The privilege is on only while the pipe is made. It is switched off again
## before `plantForeignPipe` returns, so the client under test always runs
## with ordinary rights.
##
## A token without the privilege is a FAILURE with a sentence of its own, not
## a skip: the refusal was not tested then, and the run must not look as if
## it had been.
##
## NO MOCKS: a real token, a real pipe, and the owner read back from Windows.
when defined(windows):
  import std/[os, winlean]

  import runquota_host_windows/security as windowsSecurity

  type
    ForeignPipeError* = object of CatchableError
      ## The pipe could not be prepared, so nothing was tested.

    SecurityAttributes = object
      length: int32
      descriptor: pointer
      inheritHandle: int32

    Luid = object
      low: uint32
      high: int32

    OnePrivilege = object
      ## `TOKEN_PRIVILEGES` with one entry.
      count: uint32
      luid: Luid
      attributes: uint32

  const
    PipeAccessDuplex = 0x00000003'i32
    FirstPipeInstance = 0x00080000'i32
    PipeTypeByte = 0'i32
    PipeUnlimitedInstances = 255'i32
    DefaultBufferSize = 4096'i32
    TokenAdjustPrivileges = 0x0020'u32
    TokenQuery = 0x0008'u32
    PrivilegeEnabled = 0x00000002'u32
    ErrorNotAllAssigned = 1300'i32
    EveryoneSid = "S-1-1-0"
    ForeignOwnerSddl = "O:WDD:(A;;GA;;;WD)"
      ## Owner Everyone (WD), which is never this account and never
      ## `LocalSystem`. The DACL gives Everyone full access (GA), so that
      ## Windows's own access check cannot refuse the client before the code
      ## under test sees the owner.

  proc createNamedPipeW(
    lpName: WideCString; dwOpenMode, dwPipeMode, nMaxInstances,
    nOutBufferSize, nInBufferSize, nDefaultTimeOut: int32;
    lpSecurityAttributes: pointer): Handle {.
    stdcall, dynlib: "kernel32.dll", importc: "CreateNamedPipeW".}
  proc convertStringSecurityDescriptorToSecurityDescriptorW(
    sddl: WideCString; revision: int32; descriptor: ptr pointer;
    size: ptr int32): WINBOOL {.
    stdcall, dynlib: "advapi32.dll",
    importc: "ConvertStringSecurityDescriptorToSecurityDescriptorW".}
  proc openProcessToken(process: Handle; access: uint32;
    token: ptr Handle): WINBOOL {.
    stdcall, dynlib: "advapi32.dll", importc: "OpenProcessToken".}
  proc lookupPrivilegeValueW(system, name: WideCString;
    luid: ptr Luid): WINBOOL {.
    stdcall, dynlib: "advapi32.dll", importc: "LookupPrivilegeValueW".}
  proc adjustTokenPrivileges(token: Handle; disableAll: WINBOOL;
    state: ptr OnePrivilege; length: uint32; previous: pointer;
    returned: ptr uint32): WINBOOL {.
    stdcall, dynlib: "advapi32.dll", importc: "AdjustTokenPrivileges".}

  proc fail(what: string; code: int32) =
    raise newException(ForeignPipeError, what & ": Windows error " & $code &
      " " & osErrorMsg(OSErrorCode(code)))

  proc switchRestorePrivilege(on: bool) =
    ## Switches `SeRestorePrivilege` on or off in this process's token.
    var token: Handle
    if openProcessToken(getCurrentProcess(),
        TokenAdjustPrivileges or TokenQuery, addr token) == 0:
      fail("opening this process's token", getLastError())
    defer: discard closeHandle(token)
    var state = OnePrivilege(count: 1,
      attributes: (if on: PrivilegeEnabled else: 0'u32))
    if lookupPrivilegeValueW(nil, newWideCString("SeRestorePrivilege"),
        addr state.luid) == 0:
      fail("looking up SeRestorePrivilege", getLastError())
    # AdjustTokenPrivileges reports success even when the token does not hold
    # the privilege. Only the last error tells the two apart.
    let adjusted = adjustTokenPrivileges(token, 0, addr state, 0, nil, nil)
    let code = getLastError()
    if adjusted != 0 and code == ErrorNotAllAssigned:
      raise newException(ForeignPipeError,
        "NOT TESTED: this account does not hold SeRestorePrivilege, which " &
        "Windows requires to make a pipe with a foreign owner. Run this " &
        "test elevated, as an administrator.")
    if adjusted == 0 or code != 0:
      fail("switching SeRestorePrivilege " & (if on: "on" else: "off"), code)

  proc createForeignPipe(path: string): Handle =
    var descriptor: pointer = nil
    var size: int32 = 0
    if convertStringSecurityDescriptorToSecurityDescriptorW(
        newWideCString(ForeignOwnerSddl), 1'i32, addr descriptor,
        addr size) == 0:
      fail("building the foreign pipe's security descriptor", getLastError())
    defer: localFree(descriptor)
    var attrs = SecurityAttributes(length: int32(sizeof(SecurityAttributes)),
      descriptor: descriptor, inheritHandle: 0)
    let name = newWideCString(path)
    result = createNamedPipeW(name,
      PipeAccessDuplex or FirstPipeInstance, PipeTypeByte,
      PipeUnlimitedInstances, DefaultBufferSize, DefaultBufferSize, 0'i32,
      addr attrs)
    # Read at once: building the message could change the last error.
    let code = getLastError()
    if result == INVALID_HANDLE_VALUE:
      fail("creating the foreign pipe " & path, code)

  proc plantForeignPipe*(path: string): Handle =
    ## Makes a pipe at ``path`` whose owner is Everyone, and returns its
    ## server handle; the caller closes it. Raises `ForeignPipeError` when it
    ## cannot, and then no pipe is left behind.
    result = INVALID_HANDLE_VALUE
    var ready = false
    try:
      switchRestorePrivilege(on = true)
      try:
        result = createForeignPipe(path)
      finally:
        switchRestorePrivilege(on = false)
      # Read the owner back: with any other owner a refusal would prove
      # nothing.
      let info = windowsSecurity.kernelObjectSecurity(result)
      if info.errorCode != 0:
        fail("reading the foreign pipe's owner", int32(info.errorCode))
      if info.ownerSid != EveryoneSid:
        raise newException(ForeignPipeError, "the foreign pipe's owner is " &
          info.ownerSid & ", not " & EveryoneSid)
      ready = true
    finally:
      if not ready and result != INVALID_HANDLE_VALUE:
        discard closeHandle(result)
