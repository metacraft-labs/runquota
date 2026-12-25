## Writing in the host file's folder: the edit lock and the file itself.
##
## Every name `runquota config set` makes or replaces is made THROUGH THE
## FOLDER IT JUDGED, never by a path looked up again, and never by following
## a link:
##
## - The folder is judged first, for writing (`hostFolderRefusal`): it and
##   every folder above it pass the host file's rule, and no account but a
##   trusted one may make entries in it, sticky or not.
## - POSIX: the folder is opened as a directory and must be the one the walk
##   judged (device and inode). The lock is opened in it with
##   `openat(O_CREAT | O_NOFOLLOW)` and must be a regular file. The new
##   file is made under a random 128-bit name with
##   `openat(O_CREAT | O_EXCL | O_NOFOLLOW)`, given its mode through the
##   descriptor, written, flushed, renamed over the host file with
##   `renameat` in the same folder, and the folder is flushed.
## - Windows: the lock and the new file are opened with
##   `FILE_FLAG_OPEN_REPARSE_POINT` (a link is opened as itself); the lock
##   must be neither a link nor a folder; the new file is made with
##   `CREATE_NEW` under a random name, written, flushed, and renamed over the
##   host file through its own handle. The host's own file is MADE with an
##   explicit security descriptor (owner Administrators; a protected DACL:
##   full control for SYSTEM and Administrators, read for Users). Program
##   Files' inherited CREATOR OWNER grant would otherwise give the account
##   that made it full control, and on client editions that account is the
##   administrator's own, which the host file's rule does not trust. A link
##   (reparse point) at the host file is refused.

import std/[os, strutils, sysrand]

import ./host_file_trust

when defined(posix):
  import std/posix
  # From the C headers, not from std/posix: its macOS arm declares none of
  # them, and the values differ between platforms (see store_files.nim).
  var oNoFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
  var oDirectory {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
  var atSymlinkNoFollow {.importc: "AT_SYMLINK_NOFOLLOW",
    header: "<fcntl.h>".}: cint
  proc openat(dirfd: cint; path: cstring; flags: cint; mode: Mode): cint {.
    importc: "openat", header: "<fcntl.h>".}
  proc renameat(olddirfd: cint; oldpath: cstring; newdirfd: cint;
                newpath: cstring): cint {.
    importc: "renameat", header: "<stdio.h>".}
  proc fstatat(dirfd: cint; path: cstring; st: var Stat; flags: cint): cint {.
    importc: "fstatat", header: "<sys/stat.h>".}
  proc unlinkat(dirfd: cint; path: cstring; flags: cint): cint {.
    importc: "unlinkat", header: "<unistd.h>".}
elif defined(windows):
  import std/winlean
  const
    OpenReparsePoint = 0x00200000'i32
    DeleteAccess = 0x00010000'i32
    OpenAlwaysDisposition = 4'i32
    FileRenameInfoClass = 3'i32
    FileDispositionInfoClass = 4'i32
    FileReadAttributes = 0x00000080'i32
    SddlRevision1 = 1'i32
    HostFileSddl = "O:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;BU)"
      ## The host's own file: owner Administrators; protected, so nothing
      ## of the folder is inherited.
  when sizeof(pointer) != 8:
    {.error: "the host file writer builds FILE_RENAME_INFO for 64-bit Windows only".}
  proc convertStringSecurityDescriptorToSecurityDescriptorW(sddl: WideCString;
      revision: int32; descriptor: var pointer; size: pointer): WINBOOL {.
    stdcall, dynlib: "advapi32",
    importc: "ConvertStringSecurityDescriptorToSecurityDescriptorW".}
  proc localFree(memory: pointer): pointer {.
    stdcall, dynlib: "kernel32", importc: "LocalFree".}
  proc setFileInformationByHandle(file: Handle; class: int32; info: pointer;
                                  size: int32): WINBOOL {.
    stdcall, dynlib: "kernel32", importc: "SetFileInformationByHandle".}

type
  HostFolder* = object
    ## A folder judged for writing and, on POSIX, open.
    path*: string
    adminOwner*: bool
      ## The host's own folder: what is made in it is given an
      ## administrators' owner where the platform would not.
    when defined(posix):
      fd: cint = -1

  HostFileWriteError* = object of IOError
    ## A write in the host file's folder that was refused or failed.

proc fail(message: string) {.noreturn.} =
  raise newException(HostFileWriteError, message)

proc randomTempName(name: string): string =
  ## `.<name>.tmp-<32 hex digits>`: 128 random bits, so the name cannot be
  ## known before it is made.
  var bytes: array[16, byte]
  if not urandom(bytes):
    fail("no random name could be drawn for a new " & name)
  result = "." & name & ".tmp-"
  for b in bytes:
    result.add(toHex(b, 2).toLowerAscii)

proc openHostFolder*(dir: string; readerNamedIt: bool;
                     afterJudge: proc () {.gcsafe.} = nil): HostFolder =
  ## Judge `dir` for writing and open it. Raises `HostFileWriteError` with
  ## why when it may not be written in. `afterJudge`: for a test, run
  ## between the judging and the open.
  result.path = dir
  result.adminOwner = not readerNamedIt
  when not defined(posix):
    let refusal = hostFolderRefusal(dir, readerNamedIt)
    if refusal.len > 0:
      fail(refusal)
  else:
    let judged = hostFolderJudged(dir, readerNamedIt)
    if judged.refusal.len > 0:
      fail(judged.refusal)
    if afterJudge != nil:
      afterJudge()
    let fd = posix.open(cstring(dir), O_RDONLY or oDirectory or O_CLOEXEC)
    if fd < 0:
      fail(dir & " cannot be opened (" & $strerror(errno) & ")")
    var st: Stat
    if fstat(fd, st) != 0 or uint64(st.st_dev) != judged.device or
        uint64(st.st_ino) != judged.inode:
      discard posix.close(fd)
      fail(dir & " changed while it was judged")
    result.fd = fd

proc close*(folder: var HostFolder) =
  ## Close the folder. Idempotent.
  when defined(posix):
    if folder.fd >= 0:
      discard posix.close(folder.fd)
      folder.fd = -1

when defined(posix):
  proc openLockIn*(folder: HostFolder; name: string): cint =
    ## Open, or make, the lock file `name` in `folder`: no link followed,
    ## and it must be a regular file.
    let fd = openat(folder.fd, cstring(name),
      O_RDWR or O_CREAT or oNoFollow or O_CLOEXEC, Mode(0o644))
    if fd < 0:
      fail("cannot open the edit lock " & folder.path / name & ": " &
        $strerror(errno))
    var st: Stat
    if fstat(fd, st) != 0 or not S_ISREG(st.st_mode):
      discard posix.close(fd)
      fail("the edit lock " & folder.path / name & " is not a regular file")
    fd
elif defined(windows):
  proc openLockIn*(folder: HostFolder; name: string): Handle =
    ## Open, or make, the lock file `name` in `folder`: a link is opened as
    ## itself and refused, and so is a folder.
    let path = folder.path & "\\" & name
    let handle = createFileW(newWideCString(path),
      GENERIC_READ or GENERIC_WRITE,
      FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
      OpenAlwaysDisposition, FILE_ATTRIBUTE_NORMAL or OpenReparsePoint,
      Handle(0))
    if handle == INVALID_HANDLE_VALUE:
      fail("cannot open the edit lock " & path & ": " &
        osErrorMsg(osLastError()))
    var info: BY_HANDLE_FILE_INFORMATION
    if getFileInformationByHandle(handle, addr info) == 0 or
        (info.dwFileAttributes and (FILE_ATTRIBUTE_REPARSE_POINT or
          FILE_ATTRIBUTE_DIRECTORY)) != 0:
      discard closeHandle(handle)
      fail("the edit lock " & path & " is not a regular file")
    handle

proc replaceFileIn*(folder: HostFolder; name, text: string;
                    tempName = "") =
  ## Replace `name` in `folder` with `text`, so that a reader sees the old
  ## file or the new one and never a part of either, and so that nothing is
  ## written anywhere but a new file this call made in `folder`.
  ## `tempName`: for a test, the new file's name instead of a random one.
  let temp = if tempName.len > 0: tempName else: randomTempName(name)
  when defined(posix):
    var st: Stat
    if fstatat(folder.fd, cstring(name), st, atSymlinkNoFollow) == 0 and
        S_ISLNK(st.st_mode):
      fail(folder.path / name & " is a symbolic link: it is managed " &
        "declaratively (services.runquotad.hostConfig under Nix), so " &
        "change it there")
    let fd = openat(folder.fd, cstring(temp),
      O_WRONLY or O_CREAT or O_EXCL or oNoFollow or O_CLOEXEC, Mode(0o644))
    if fd < 0:
      fail("cannot create " & folder.path / temp & ": " & $strerror(errno))
    var written = false
    try:
      # Through the descriptor: the umask may have narrowed the mode, and
      # the daemon's account reads the file.
      if fchmod(fd, Mode(0o644)) != 0:
        fail("cannot set the mode of " & folder.path / temp & ": " &
          $strerror(errno))
      var offset = 0
      while offset < text.len:
        let n = posix.write(fd, unsafeAddr text[offset], text.len - offset)
        if n < 0:
          if errno == EINTR: continue
          fail("cannot write " & folder.path / temp & ": " & $strerror(errno))
        offset += n
      if fsync(fd) != 0:
        fail("cannot flush " & folder.path / temp & ": " & $strerror(errno))
      discard posix.close(fd)
      written = true
      if renameat(folder.fd, cstring(temp), folder.fd, cstring(name)) != 0:
        fail("cannot rename " & folder.path / temp & " to " & name & ": " &
          $strerror(errno))
      # The rename is done; a folder that cannot be flushed loses at most
      # the rename on a crash, which leaves the old file whole.
      discard fsync(folder.fd)
    except HostFileWriteError:
      if not written:
        discard posix.close(fd)
      discard unlinkat(folder.fd, cstring(temp), 0)
      raise
  elif defined(windows):
    let tempPath = folder.path & "\\" & temp
    let targetPath = folder.path & "\\" & name
    # A link (reparse point) at the host file is refused, as on POSIX.
    let existing = createFileW(newWideCString(targetPath), FileReadAttributes,
      FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
      OPEN_EXISTING, OpenReparsePoint or FILE_FLAG_BACKUP_SEMANTICS, Handle(0))
    if existing != INVALID_HANDLE_VALUE:
      var info: BY_HANDLE_FILE_INFORMATION
      let ok = getFileInformationByHandle(existing, addr info) != 0
      discard closeHandle(existing)
      if not ok or (info.dwFileAttributes and (FILE_ATTRIBUTE_REPARSE_POINT or
          FILE_ATTRIBUTE_DIRECTORY)) != 0:
        fail(targetPath & " is a link (a reparse point) or a folder: " &
          "replace it with a file")
    var attributes: SECURITY_ATTRIBUTES
    var descriptor: pointer = nil
    if folder.adminOwner:
      if convertStringSecurityDescriptorToSecurityDescriptorW(
          newWideCString(HostFileSddl), SddlRevision1, descriptor, nil) == 0:
        fail("cannot build the host file's rights: " &
          osErrorMsg(osLastError()))
      attributes.nLength = int32(sizeof(attributes))
      attributes.lpSecurityDescriptor = descriptor
    # Made with its owner and rights: an owner other than the maker's needs
    # the Administrators group in the maker's token (an elevated run).
    let handle = createFileW(newWideCString(tempPath),
      GENERIC_WRITE or DeleteAccess, 0,
      (if descriptor != nil: addr attributes else: nil), CREATE_NEW,
      FILE_ATTRIBUTE_NORMAL or OpenReparsePoint, Handle(0))
    let made = osLastError()
    if descriptor != nil:
      discard localFree(descriptor)
    if handle == INVALID_HANDLE_VALUE:
      # ERROR_INVALID_OWNER: the maker's token may not name Administrators
      # as the owner; an elevated run may.
      fail("cannot create " & tempPath & ": " & osErrorMsg(made) &
        (if folder.adminOwner and made.int32 == 1307'i32:
          " (run it as an administrator)" else: ""))
    var renamed = false
    try:
      var offset = 0
      while offset < text.len:
        var got: int32
        if writeFile(handle, unsafeAddr text[offset],
            int32(text.len - offset), addr got, nil) == 0:
          fail("cannot write " & tempPath & ": " & osErrorMsg(osLastError()))
        offset += int(got)
      if flushFileBuffers(handle) == 0:
        fail("cannot flush " & tempPath & ": " & osErrorMsg(osLastError()))
      # FILE_RENAME_INFO on 64-bit: ReplaceIfExists (4 bytes, padded to 8),
      # RootDirectory (8), FileNameLength in bytes (4), then the name.
      let target = newWideCString(targetPath)
      let chars = target.len
      var info = newSeq[byte](20 + (chars + 1) * 2)
      info[0] = 1
      let nameBytes = int32(chars * 2)
      copyMem(addr info[16], unsafeAddr nameBytes, 4)
      for k in 0 ..< chars:
        let unit = uint16(target[k])
        copyMem(addr info[20 + 2 * k], unsafeAddr unit, 2)
      if setFileInformationByHandle(handle, FileRenameInfoClass, addr info[0],
          int32(info.len)) == 0:
        fail("cannot rename " & tempPath & " to " & name & ": " &
          osErrorMsg(osLastError()))
      renamed = true
    finally:
      if not renamed:
        var delete: byte = 1
        discard setFileInformationByHandle(handle, FileDispositionInfoClass,
          addr delete, 1)
      discard closeHandle(handle)
  else:
    writeFile(folder.path / name, text)
