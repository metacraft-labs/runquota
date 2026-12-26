## Whether the host file may be read as the host's: only an administrator can
## have changed it.
##
## The host file sets the budget, the enforcement and the fleet hub of every
## daemon and client that reads it. Read from a place another account can
## write, it would be that account's settings, not the host's. So ``readHostConfig``
## ignores such a file, keeps the built-in defaults, and says why
## (``HostConfig.ignoredReason``). It ignores rather than refuses to start:
## an account that can only make the file be ignored gets the defaults, not
## a host whose daemons will not start.
##
## TRUSTED OWNERS. The host's own path (``hostConfigPath``) is read by every
## account, so only
## root, or on Windows SYSTEM, Administrators and TrustedInstaller, may own
## it. A path the reader names itself (``runquotad --host-config``,
## ``runquota config --file``) was chosen by the account that reads it, so
## that account is trusted for it too; every other rule is the same.
##
## POSIX (``posixHostFileRefusal``): the path is followed one name at a time,
## through every link, from ``/``, so the folders of each link and of the
## final file are all judged. The final file must be a regular file owned by
## a trusted owner that its group and others cannot write. Every folder and
## every link must be owned by a trusted owner, and no folder may be writable
## by its group or by others unless it is sticky and owned by root: the Nix
## store (``/nix/store``, root ``1775``), into which a Nix-managed
## ``/etc/runquota/runquotad.toml`` links. In a sticky folder nobody can
## rename or remove an entry they do not own, and every entry this walk
## passes must be a trusted owner's.
##
## WINDOWS (``windowsHostFileRefusal``): the file and every folder above it,
## up to but not including the drive root, are judged with the trusted
## principals: none may be a junction or symbolic link, and none may grant
## another principal a right that changes it, whether the grant applies to
## it or only to what is created below it (an inheritable grant). The host
## file is ``<Program Files>\runquota\etc\runquotad.toml``: below Program
## Files only administrators may create anything. The reader opens the file
## once, judges that handle, and reads from it (``readTrustedHostFile``).
## The drive root is left out because its stock DACL lets every user create
## a folder, but not replace or rename one an administrator made.

import std/[os, sequtils, strutils]

import runquota_core/directory_trust
import ./host_object_security

export host_object_security

when defined(posix):
  import std/posix

const MaxLinkHops = 40
  ## As the kernel's own limit on links in one path lookup.

type MacAclEntry* = object
  ## One entry of a macOS extended access list, as the rule needs it.
  allow*: bool
    ## An allow entry; a deny entry takes rights away and is never refused.
  rights*: uint32
    ## The entry's rights, as the bits of macOS's ``acl_perm_t``.

const macAclChangeRights* = (1'u32 shl 2) or (1'u32 shl 4) or
    (1'u32 shl 5) or (1'u32 shl 6) or (1'u32 shl 8) or (1'u32 shl 10) or
    (1'u32 shl 12) or (1'u32 shl 13)
  ## The macOS rights that change a file or a folder or what lies in it:
  ## write data (add a file), delete, append data (add a folder), delete a
  ## child, write attributes, write extended attributes, write the access
  ## list, and change the owner.

proc macAclRefusal*(name: string; entries: openArray[MacAclEntry]): string =
  ## "" unless an entry of ``name``'s extended access list allows a right
  ## that changes it. On macOS such a list stands beside the mode and is not
  ## seen in it. Every allow entry with such a right is refused, whoever it
  ## names: the trusted owners need none. Pure.
  for entry in entries:
    if entry.allow and (entry.rights and macAclChangeRights) != 0:
      return name & " has an access list entry that lets an account " &
        "change it"
  ""

when defined(posix):
  proc macAclListEnd*(errnoAfter: cint): string =
    ## "" when the ``errno`` left by the ``acl_get_entry`` call that ended an
    ## access-list walk says the list has no more entries; otherwise why the
    ## walk failed, as the system says it. macOS ends the list with -1 and
    ## ``EINVAL``; any other error is a list that was not read to its end,
    ## and such a list is refused like one that cannot be read at all: a
    ## walk cut short could have missed the entry that changes the file.
    ## (``EINVAL`` is also a bad handle's error, which a walk of a list just
    ## read cannot meet.)
    if errnoAfter == EINVAL:
      return ""
    let said = $strerror(errnoAfter)
    if said.len > 0: said else: "error " & $errnoAfter

when defined(macosx):
  # Declared here, not from <sys/acl.h>: its enum pointer types would not
  # match Nim's; the calls are those of libSystem.
  proc acl_get_link_np(path: cstring; kind: cint): pointer {.importc,
      cdecl.}
  proc acl_get_entry(acl: pointer; entryId: cint;
                     entry: ptr pointer): cint {.importc, cdecl.}
  proc acl_get_tag_type(entry: pointer; tag: ptr cint): cint {.importc,
      cdecl.}
  proc acl_get_permset(entry: pointer; permset: ptr pointer): cint {.importc,
      cdecl.}
  proc acl_get_perm_np(permset: pointer; perm: cint): cint {.importc, cdecl.}
  proc acl_free(item: pointer): cint {.importc, cdecl.}

  proc readMacAcl*(path: string): tuple[entries: seq[MacAclEntry];
                                        error: string] =
    ## The extended access list of ``path`` itself (a link is not followed);
    ## none when it has none or its file system keeps none.
    const aclTypeExtended = 0x00000100'i32
    const aclExtendedAllow = 1'i32
    let acl = acl_get_link_np(cstring(path), aclTypeExtended)
    if acl == nil:
      if errno in [ENOENT, ENOTSUP, EOPNOTSUPP]:
        return
      result.error = $strerror(errno)
      return
    defer: discard acl_free(acl)
    var entry: pointer
    var which = 0'i32 # ACL_FIRST_ENTRY, then ACL_NEXT_ENTRY (-1)
    while true:
      # The end of the list and a failure both return -1: errno tells them
      # apart, so it is cleared first and judged when the walk stops.
      errno = 0
      if acl_get_entry(acl, which, addr entry) != 0:
        result.error = macAclListEnd(errno)
        return
      which = -1
      var tag: cint
      var permset: pointer
      if acl_get_tag_type(entry, addr tag) != 0 or
          acl_get_permset(entry, addr permset) != 0:
        result.error = $strerror(errno)
        return
      var rights = 0'u32
      for bit in 0 .. 31:
        let right = 1'u32 shl bit
        if (macAclChangeRights and right) != 0 and
            acl_get_perm_np(permset, cint(right)) == 1:
          rights = rights or right
      result.entries.add(MacAclEntry(allow: tag == aclExtendedAllow,
        rights: rights))

  proc macPathAclRefusal(path, name: string): string =
    ## ``macAclRefusal`` of the list at ``path``, said as ``name``; a list
    ## that cannot be read is refused.
    let found = readMacAcl(path)
    if found.error.len > 0:
      return name & " has an access list that cannot be read (" &
        found.error & ")"
    macAclRefusal(name, found.entries)

when defined(posix):
  type PosixJudged* = object
    refusal*: string
      ## "" when the file passes; otherwise why not, in one phrase.
    device*, inode*: uint64
      ## The file the walk judged, for a reader to open no other.

  proc posixWalk(path: string; owners: openArray[uint32];
                 folder: bool; root: string): PosixJudged =
    ## The walk of ``posixHostFileJudged``; with ``folder``, ``path`` must
    ## end at a directory a file may be MADE in: one that passes the folder
    ## rule and that its group and others cannot write at all, sticky or
    ## not (in a sticky folder another account could still make entries).
    ## ``root``: the folder the walk takes as ``/``, for a test; every name
    ## is looked up below it and an absolute link leads back to it. The
    ## names said are the path's own.
    template refuse(why: string): untyped =
      return PosixJudged(refusal: why)
    template at(name: string): string =
      (if root == "/": name else: root & name)
    template aclRefusal(name: string): string =
      when defined(macosx): macPathAclRefusal(at(name), name) else: ""
    if not path.isAbsolute:
      refuse(path & " is not an absolute path")
    template owned(name: string; st: Stat): string =
      (if uint32(st.st_uid) notin owners: name & " is owned by uid " &
        $st.st_uid else: "")
    var st: Stat
    if lstat(at("/").cstring, st) != 0:
      refuse("/ cannot be read (" & $strerror(errno) & ")")
    var refusal = owned("/", st)
    if refusal.len == 0:
      refusal = aclRefusal("/")
    if refusal.len > 0:
      refuse(refusal)
    if (int(st.st_mode) and 0o022) != 0 and
        not ((int(st.st_mode) and 0o1000) != 0 and st.st_uid == 0):
      refuse("/ may be changed by its group or others (mode " & toOct(int(
          st.st_mode) and 0o7777, 4) & ")")
    var current = "/"
    var pending: seq[string] = @[]
    for part in path.split('/'):
      pending.add(part)
    var hops = 0
    while pending.len > 0:
      let name = pending[0]
      pending.delete(0)
      if name.len == 0 or name == ".":
        continue
      if name == "..":
        current = current.parentDir
        if current.len == 0:
          current = "/"
        continue
      let next = if current == "/": "/" & name else: current & "/" & name
      if lstat(at(next).cstring, st) != 0:
        refuse(next & " cannot be read (" & $strerror(errno) & ")")
      refusal = owned(next, st)
      if refusal.len == 0:
        refusal = aclRefusal(next)
      if refusal.len > 0:
        refuse(refusal)
      if S_ISLNK(st.st_mode):
        inc hops
        if hops > MaxLinkHops:
          refuse(path & " passes more than " & $MaxLinkHops & " links")
        let target =
          try: expandSymlink(at(next))
          except OSError as err:
            refuse(next & " cannot be read (" & err.msg & ")")
        var rest: seq[string] = @[]
        for part in target.split('/'):
          rest.add(part)
        pending = rest & pending
        if target.isAbsolute:
          current = "/"
        continue
      let mode = int(st.st_mode)
      if S_ISDIR(st.st_mode):
        let othersWrite = (mode and 0o022) != 0
        let sticky = (mode and 0o1000) != 0
        if othersWrite and not (sticky and st.st_uid == 0):
          refuse(next & " may be changed by its group or others (mode " & toOct(
              mode and 0o7777, 4) & ")")
        if folder and not pending.anyIt(it.len > 0 and it != "."):
          if othersWrite:
            refuse(next & " lets its group or others make entries in it " &
              "(mode " & toOct(mode and 0o7777, 4) & ")")
          return PosixJudged(device: uint64(st.st_dev),
            inode: uint64(st.st_ino))
        current = next
        continue
      if folder or pending.anyIt(it.len > 0 and it != "."):
        refuse(next & " is not a directory")
      if not S_ISREG(st.st_mode):
        refuse(next & " is not a regular file")
      if (mode and 0o022) != 0:
        refuse(next & " may be changed by its group or others (mode " &
          toOct(mode and 0o7777, 4) & ")")
      return PosixJudged(device: uint64(st.st_dev), inode: uint64(st.st_ino))
    if folder:
      # The walk ended at "/" itself.
      PosixJudged(refusal: path & " is not a folder a host file may be in")
    else:
      PosixJudged(refusal: path & " names a directory")

  proc posixHostFileJudged*(path: string; owners: openArray[uint32];
                            root = "/"): PosixJudged =
    ## ``posixHostFileRefusal``, and which file passed.
    posixWalk(path, owners, folder = false, root)

  proc posixHostFolderJudged*(dir: string; owners: openArray[uint32];
                              root = "/"): PosixJudged =
    ## Whether a host file may be MADE in folder ``dir``: ``dir`` and every
    ## name on its path, links followed, pass as folders, and no account but
    ## the trusted ones may make entries in ``dir`` (sticky is not enough);
    ## and which folder passed, for a writer to open no other.
    posixWalk(dir, owners, folder = true, root)

  proc posixHostFileRefusal*(path: string; owners: openArray[uint32];
                             root = "/"): string =
    ## "" when every name on ``path``, links followed, passes the rule above
    ## with ``owners`` as the trusted accounts; otherwise the first that does
    ## not, and why, in one phrase. ``root``: as for ``posixWalk``.
    posixHostFileJudged(path, owners, root).refusal


proc windowsJudged(path: string; folders: seq[string]; read: HostObjectReader;
                   selfSid: string): string =
  ## The first of ``path`` (when not empty) and ``folders`` that may be
  ## changed by others than the trusted principals and ``selfSid``.
  var trusted = @trustedPrincipals
  if selfSid.len > 0:
    trusted.add(selfSid)
  var judgedPaths = if path.len > 0: @[path] else: @[]
  judgedPaths.add(folders)
  for judged in judgedPaths:
    let refusal = hostObjectRefusal(read(judged), trusted)
    if refusal.len > 0:
      return judged & ": " & refusal
  ""

proc windowsFolders(dir: string): seq[string] =
  ## ``dir`` and the folders above it, by Windows' separators on every host
  ## (`parentDir` splits at `/` only off Windows, and this rule is checked
  ## everywhere), down to but not including the drive root.
  for folder in windowsDirectoryChain(dir):
    if folder.len <= 3:
      break # the drive root
    result.add(folder)

proc windowsHostFolderRefusal*(dir: string; read: HostObjectReader;
                               selfSid: string): string =
  ## "" when a host file may be MADE in ``dir``: ``dir`` and every folder
  ## above it pass the rule (``windowsHostFileRefusal``'s folder part).
  ## Pure, given ``read``.
  let folders = windowsFolders(dir)
  if folders.len == 0:
    return dir & " is not a folder below the drive root"
  windowsJudged("", folders, read, selfSid)

proc windowsHostFileRefusal*(path: string; read: HostObjectReader;
                             selfSid: string): string =
  ## "" when the file at ``path`` and its directory may be changed only by
  ## the trusted principals and ``selfSid``; otherwise which one may not, and
  ## why. Pure, given ``read``: checked on every host.
  let cut = path.rfind({'\\', '/'})
  if cut < 2:
    return path & " is not a file below a drive-qualified folder"
  let folders = windowsFolders(path[0 ..< cut])
  if folders.len == 0:
    return path & " is not in a folder below the drive root"
  windowsJudged(path, folders, read, selfSid)

when defined(windows):
  proc trustedSelfSid(readerNamedIt: bool): string =
    ## THE OWN-ACCOUNT ACCEPTANCE, in this one place for every check: a
    ## path the reading account named itself may also be that account's.
    if readerNamedIt: processAccountSid() else: ""
elif defined(posix):
  proc trustedOwners(readerNamedIt: bool): seq[uint32] =
    ## THE OWN-ACCOUNT ACCEPTANCE, in this one place for every check: a
    ## path the reading account named itself may also be that account's.
    if readerNamedIt: @[0'u32, uint32(geteuid())] else: @[0'u32]

proc hostFileRefusal*(path: string; readerNamedIt: bool): string =
  ## "" when the host file at ``path`` may be read as the host's; otherwise
  ## why not. ``path`` exists. ``readerNamedIt``: the reading account named
  ## this path itself, so it is trusted as its owner too.
  when defined(windows):
    windowsHostFileRefusal(path, readPathSecurity,
      trustedSelfSid(readerNamedIt))
  elif defined(posix):
    posixHostFileRefusal(path, trustedOwners(readerNamedIt))
  else:
    ""

proc hostFolderRefusal*(dir: string; readerNamedIt: bool): string =
  ## "" when a host file may be MADE in folder ``dir`` (judged BEFORE
  ## anything is written there, the edit lock included); otherwise why not.
  when defined(windows):
    windowsHostFolderRefusal(dir, readPathSecurity,
      trustedSelfSid(readerNamedIt))
  elif defined(posix):
    posixHostFolderJudged(dir, trustedOwners(readerNamedIt)).refusal
  else:
    ""

when defined(posix):
  proc hostFolderJudged*(dir: string; readerNamedIt: bool): PosixJudged =
    ## ``hostFolderRefusal``, and which folder passed (device, inode), so
    ## that a writer opens that folder and no other.
    posixHostFolderJudged(dir, trustedOwners(readerNamedIt))

type HostFileRead* = object
  ## What `readTrustedHostFile` found.
  absent*: bool
    ## No file at the path: the defaults, and nothing to say.
  refusal*: string
    ## Why the file may not be read as the host's (the rule's judgement): the
    ## readers ignore it and use the defaults. "" when it was read.
  error*: string
    ## Why the file could not be opened or read, when that is NOT the rule's
    ## judgement: the readers raise, so a daemon keeps the budget it has.
    ## Another account that may read the file can make an open or a read
    ## fail; that must not turn a sound file into the defaults.
  text*: string
    ## The bytes of the very file that was judged.

when defined(posix):
  proc readJudgedPosixFile*(path: string; owners: openArray[uint32];
                            afterWalk: proc () {.gcsafe.} = nil): HostFileRead =
    ## Judge ``path``, open it ONCE, check that the open file is the one the
    ## walk judged (device and inode) and still passes the file rule, and
    ## read that descriptor: a name changed after the walk is never read.
    ## ``afterWalk``: for a test, run between the walk and the open.
    let judged = posixHostFileJudged(path, owners)
    if judged.refusal.len > 0:
      return HostFileRead(refusal: judged.refusal)
    if afterWalk != nil:
      afterWalk()
    let fd = posix.open(cstring(path), O_RDONLY or O_CLOEXEC or O_NOCTTY or
      O_NONBLOCK)
    if fd < 0:
      return HostFileRead(error: path & " cannot be opened (" &
        $strerror(errno) & ")")
    defer: discard posix.close(fd)
    var st: Stat
    if fstat(fd, st) != 0:
      return HostFileRead(error: path & " cannot be read (" &
        $strerror(errno) & ")")
    # Only an account the walk trusts can change a judged path, so a file
    # that is not the one judged is an edit that raced this read: an error,
    # read again later, and not the defaults.
    if uint64(st.st_dev) != judged.device or
        uint64(st.st_ino) != judged.inode:
      return HostFileRead(error: path & " changed while it was judged")
    if not S_ISREG(st.st_mode) or uint32(st.st_uid) notin owners or
        (int(st.st_mode) and 0o022) != 0:
      return HostFileRead(refusal: path & " changed while it was judged")
    var buffer = newString(65536)
    while true:
      let n = posix.read(fd, addr buffer[0], buffer.len)
      if n < 0:
        if errno == EINTR: continue
        return HostFileRead(error: path & " cannot be read (" &
          $strerror(errno) & ")")
      if n == 0: break
      result.text.add(buffer[0 ..< n])

const
  sharingRetries* = 20
  sharingRetryMs* = 250
    ## How long a reader tries again to open a host file that another
    ## program holds without sharing it: 20 times 250 ms, 5 s.

when defined(windows):
  import std/winlean

  proc windowsReadJudged(path: string; selfSid: string): HostFileRead =
    ## Open the file ONCE -- a link opened as itself, and no sharing for
    ## write or delete, so nobody may change or replace it while it is open
    ## and a program that has it open for writing makes the open fail --
    ## judge that handle and every folder above it, and read that handle.
    let cut = path.rfind({'\\', '/'})
    if cut < 2:
      return HostFileRead(refusal: path &
        " is not a file below a drive-qualified folder")
    let folders = windowsFolders(path[0 ..< cut])
    if folders.len == 0:
      return HostFileRead(refusal: path &
        " is not in a folder below the drive root")
    const readControl = 0x00020000'i32
    const sharingViolation = 32'i32
    # The folders are judged before the open as well as after it. The open
    # walks them by name, so a folder exchanged in between could be reached
    # only by one who held a right to change it at the first judgement.
    let before = windowsJudged("", folders, readPathSecurity, selfSid)
    # Another program may have the file open without sharing it for a
    # moment (an editor, a scanner); the open is tried again for a while
    # before it is an error.
    var handle = INVALID_HANDLE_VALUE
    var code = 0'i32
    for attempt in 0 ..< sharingRetries:
      if attempt > 0:
        sleep(sharingRetryMs)
      handle = createFileW(newWideCString(path),
        GENERIC_READ or readControl, FILE_SHARE_READ, nil, OPEN_EXISTING,
        FILE_FLAG_OPEN_REPARSE_POINT, Handle(0))
      if handle != INVALID_HANDLE_VALUE:
        break
      code = osLastError().int32
      if code != sharingViolation:
        break
    if handle == INVALID_HANDLE_VALUE:
      if code in [ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND]:
        return HostFileRead(absent: true)
      if code == sharingViolation:
        return HostFileRead(error: path &
          " is open in another program that does not share it for " &
          "reading, for " & $(sharingRetries * sharingRetryMs div 1000) &
          " s; close that program, or find it with the Resource Monitor")
      return HostFileRead(error: path & " cannot be opened (error " &
        $code & ")")
    defer: discard closeHandle(handle)
    if before.len > 0:
      return HostFileRead(refusal: before)
    let fileSecurity = readHandleSecurity(handle)
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == path: fileSecurity else: readPathSecurity(p)
    let refusal = windowsJudged(path, folders, read, selfSid)
    if refusal.len > 0:
      return HostFileRead(refusal: refusal)
    var buffer = newString(65536)
    while true:
      var got: int32
      if readFile(handle, addr buffer[0], int32(buffer.len), addr got,
          nil) == 0:
        return HostFileRead(error: path & " cannot be read (error " &
          $osLastError().int32 & ")")
      if got == 0: break
      result.text.add(buffer[0 ..< got])

proc readTrustedHostFile*(path: string; readerNamedIt: bool): HostFileRead =
  ## The host file at ``path`` judged by ``hostFileRefusal``'s rule and read
  ## through the one open that was judged, so what is read is what passed.
  when defined(windows):
    windowsReadJudged(path, trustedSelfSid(readerNamedIt))
  elif defined(posix):
    # A dangling link is no file, as for every reader before.
    if not fileExists(path):
      return HostFileRead(absent: true)
    readJudgedPosixFile(path, trustedOwners(readerNamedIt))
  else:
    try: HostFileRead(text: readFile(path))
    except IOError as err: HostFileRead(error: path & " cannot be read (" &
        err.msg & ")")

proc ignoredHostFileText*(path, refusal: string): string =
  ## The one line every reader prints for an ignored host file.
  path & " is ignored and the built-in defaults are used: " & refusal &
    "; only an administrator (root) may be able to change the host file " &
    "and every folder on its path (or the reading account, for a file it " &
    "names on its own command line); to use it again, replace it with a " &
    "new file: changing its rights alone is not enough"
