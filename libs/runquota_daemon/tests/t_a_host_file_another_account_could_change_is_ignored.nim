## A host file that another account could have changed is ignored: every
## reader keeps the built-in defaults and says why (`host_file_trust`).
##
## Run on the real file system: each case makes a file, a folder or a link
## with the mode it is about. The trusted accounts are root and this test's
## own; the production rule's "root only" side is checked by asking for
## owners {0}, which every file this (non-root) test makes then fails.

import std/[options, os, sequtils, strutils, tempfiles, unittest]

import runquota_core/directory_trust
import runquota_daemon/host_config
import runquota_daemon/host_file_trust
import runquota_daemon/host_file_write
import ../../../tests/support/reasoned_skip

when defined(posix):
  import std/posix

const Budget = "schema = \"runquota.host-config.v1\"\n\n[machine]\n" &
  "memory_bytes = 1\n\n[enforcement]\nmemoryCap = \"off\"\n"

when defined(posix):
  let selfUid = uint32(geteuid())

  template writeBudget(dir, name: string; mode: int): string =
    let file = dir / name
    writeFile(file, Budget)
    doAssert chmod(file.cstring, Mode(mode)) == 0
    file

  template setMode(path: string; mode: int) =
    doAssert chmod(path.cstring, Mode(mode)) == 0

  suite "a host file only an administrator or its reader can change":
    let root = createTempDir("runquota-host-file-", "")
    setMode(root, 0o700)

    test "a file in a private folder is read":
      let dir = root / "private"
      createDir(dir)
      setMode(dir, 0o755)
      let file = writeBudget(dir, "runquotad.toml", 0o644)
      check posixHostFileRefusal(file, [0'u32, selfUid]) == ""
      let host = readHostConfig(file)
      check host.ignoredReason == ""
      check host.memoryBytes == some(1'u64)

    test "a file its group may write is ignored, with the built-in defaults":
      let dir = root / "group-file"
      createDir(dir)
      setMode(dir, 0o755)
      let file = writeBudget(dir, "runquotad.toml", 0o664)
      let host = readHostConfig(file)
      check host.memoryBytes.isNone
      check host.enforcementMemoryCap.isNone
      check host.sourcePath == ""
      check (file & " may be changed by its group or others") in
        host.ignoredReason
      check "built-in defaults" in host.ignoredReason

    test "a file in a folder others may write is ignored":
      let dir = root / "open-folder"
      createDir(dir)
      let file = writeBudget(dir, "runquotad.toml", 0o644)
      setMode(dir, 0o777)
      let host = readHostConfig(file)
      check host.memoryBytes.isNone
      check (dir & " may be changed by its group or others") in
        host.ignoredReason

    test "a sticky folder is not enough unless root owns it":
      # Only root can make a sticky folder this test does not own; the
      # root-owned case is the Nix store's, read in its own case below.
      let dir = root / "sticky-own"
      createDir(dir)
      let file = writeBudget(dir, "runquotad.toml", 0o644)
      setMode(dir, 0o1777)
      if selfUid == 0:
        skip() # root's own sticky folder is the store's case
      else:
        check (dir & " may be changed by its group or others") in
          posixHostFileRefusal(file, [0'u32, selfUid])

    test "the walk judges / itself, and an absolute link leads back to it":
      # A folder of this test's own stands for /, so its mode can be set.
      let top = root / "walk-root"
      createDir(top)
      setMode(top, 0o755)
      createDir(top / "etc")
      setMode(top / "etc", 0o755)
      discard writeBudget(top / "etc", "runquotad.toml", 0o644)
      createDir(top / "real")
      setMode(top / "real", 0o755)
      discard writeBudget(top / "real", "runquotad.toml", 0o644)
      createSymlink("/real/runquotad.toml", top / "etc" / "linked.toml")
      let owners = [0'u32, selfUid]
      check posixHostFileRefusal("/etc/runquotad.toml", owners, top) == ""
      check posixHostFileRefusal("/etc/linked.toml", owners, top) == ""
      setMode(top / "real", 0o777)
      check posixHostFileRefusal("/etc/linked.toml", owners, top) ==
        "/real may be changed by its group or others (mode 0777)"
      setMode(top / "real", 0o755)
      setMode(top, 0o777)
      check posixHostFileRefusal("/etc/runquotad.toml", owners, top) ==
        "/ may be changed by its group or others (mode 0777)"
      setMode(top, 0o1777)
      if selfUid == 0:
        skip() # root's own sticky / is allowed, as the store's folder is
      else:
        check posixHostFileRefusal("/etc/runquotad.toml", owners, top) ==
          "/ may be changed by its group or others (mode 1777)"
      setMode(top, 0o755)

    test "a link is followed, and judged with its target":
      let target = root / "private" / "runquotad.toml"
      let links = root / "links"
      createDir(links)
      setMode(links, 0o755)
      createSymlink(target, links / "to-private")
      check posixHostFileRefusal(links / "to-private", [0'u32, selfUid]) == ""
      createSymlink(root / "group-file" / "runquotad.toml",
        links / "to-group-file")
      check (root / "group-file" / "runquotad.toml" &
        " may be changed by its group or others") in
        posixHostFileRefusal(links / "to-group-file", [0'u32, selfUid])
      createSymlink("../private/runquotad.toml", links / "relative")
      check posixHostFileRefusal(links / "relative", [0'u32, selfUid]) == ""
      check readHostConfig(links / "relative").memoryBytes == some(1'u64)

    test "a link in a folder others may write is ignored":
      let open = root / "open-links"
      createDir(open)
      createSymlink(root / "private" / "runquotad.toml", open / "link")
      setMode(open, 0o775)
      let host = readHostConfig(open / "link")
      check host.memoryBytes.isNone
      check (open & " may be changed by its group or others") in
        host.ignoredReason

    test "a file another account owns is ignored (root only, as for others)":
      let file = root / "private" / "runquotad.toml"
      if selfUid == 0:
        skip()
      else:
        check ("is owned by uid " & $selfUid) in
          posixHostFileRefusal(file, [0'u32])

    test "a file in the Nix store, reached through links, is read":
      # A real store file, found from this test's own compiler; nothing in
      # the store is listed. Skipped where there is no store.
      let nim = findExe("nim")
      var st: Stat
      if nim.len == 0 or lstat("/nix/store", st) != 0:
        skip()
      else:
        let real = expandFilename(nim)
        if not real.startsWith("/nix/store/"):
          skip()
        else:
          check st.st_uid == 0
          check (int(st.st_mode) and 0o1000) != 0
          check posixHostFileRefusal(real, [0'u32]) == ""
          # And through a link, as /etc/runquota/runquotad.toml reaches it.
          let viaLink = root / "private" / "store-link"
          createSymlink(real, viaLink)
          check posixHostFileRefusal(viaLink, [0'u32, selfUid]) == ""

    test "a hub in a file others may write is not used":
      let dir = root / "hub-file"
      createDir(dir)
      setMode(dir, 0o755)
      let file = dir / "runquotad.toml"
      writeFile(file, "schema = \"runquota.host-config.v1\"\n\n[fleet]\n" &
        "hub = \"https://hub.example.invalid\"\n" &
        "hub-ca-file = \"/tmp/ca.pem\"\n" &
        "token-file = \"/tmp/token\"\n" &
        "share-owners = [\"*\"]\n")
      setMode(file, 0o666)
      let host = readHostConfig(file)
      check host.fleetHub == ""
      check host.fleetHubCaFile == ""
      check host.fleetTokenFile == ""
      check host.fleetShareOwners.len == 0
      check "may be changed by its group or others" in host.ignoredReason
      setMode(file, 0o644)
      check readHostConfig(file).fleetHub == "https://hub.example.invalid"

    test "the host's own path trusts root alone":
      check isHostsOwnConfigPath(hostConfigPath)
      check not isHostsOwnConfigPath(root / "private" / "runquotad.toml")
      # Read as the host's own (every account reads it), this test's own
      # file is another account's: refused, where the same file named by its
      # reader is read.
      let file = root / "private" / "runquotad.toml"
      if selfUid == 0:
        skip()
      else:
        check ("is owned by uid " & $selfUid) in
          hostFileRefusal(file, readerNamedIt = false)
        check hostFileRefusal(file, readerNamedIt = true) == ""

    test "a link loop, a dangling link and a folder are not read":
      let dir = root / "odd"
      createDir(dir)
      setMode(dir, 0o755)
      createSymlink(dir / "b", dir / "a")
      createSymlink(dir / "a", dir / "b")
      check "passes more than 40 links" in
        posixHostFileRefusal(dir / "a", [0'u32, selfUid])
      createSymlink(dir / "absent", dir / "dangling")
      check "cannot be read" in
        posixHostFileRefusal(dir / "dangling", [0'u32, selfUid])
      check readHostConfig(dir / "dangling").ignoredReason == ""
      createDir(dir / "folder")
      setMode(dir / "folder", 0o755)
      check (dir / "folder" & " names a directory") ==
        posixHostFileRefusal(dir / "folder", [0'u32, selfUid])

    test "the file read is the very file the walk judged":
      let dir = root / "swap"
      createDir(dir)
      setMode(dir, 0o755)
      let file = writeBudget(dir, "runquotad.toml", 0o644)
      let other = writeBudget(dir, "other.toml", 0o644)
      writeFile(other, "schema = \"runquota.host-config.v1\"\n\n" &
        "[machine]\ncpu_milli = 4321\n")
      # Read as judged: its own bytes.
      let plain = readJudgedPosixFile(file, [0'u32, selfUid])
      check plain.refusal == ""
      check "cpu_milli" notin plain.text
      # The file at the path is not the one judged: not read.
      let swapped = readJudgedPosixFile(file, [0'u32, selfUid],
        proc () {.gcsafe.} =
        {.cast(gcsafe).}: moveFile(other, file))
      # An edit that raced the read: an error, so the budget in force stays.
      check swapped.error == file & " changed while it was judged"
      check swapped.refusal == ""
      check swapped.text == ""
      # The same file opened to its group after the walk: not read.
      let opened = readJudgedPosixFile(file, [0'u32, selfUid],
        proc () {.gcsafe.} =
        {.cast(gcsafe).}: setMode(file, 0o664))
      check opened.refusal == file & " changed while it was judged"
      setMode(file, 0o644)
      check readTrustedHostFile(file, readerNamedIt = true).text ==
        readFile(file)
      check readTrustedHostFile(dir / "absent.toml",
          readerNamedIt = true).absent

    test "a file that cannot be opened is an error, never the defaults":
      # Another account that may read the file can make an open or a read
      # fail. That must keep the budget in force, not drop it.
      if selfUid == 0:
        skip()
      else:
        let dir = root / "unopenable"
        createDir(dir)
        setMode(dir, 0o755)
        let file = writeBudget(dir, "runquotad.toml", 0o644)
        setMode(file, 0o000)
        let read = readTrustedHostFile(file, readerNamedIt = true)
        check read.refusal == ""
        check (file & " cannot be opened") in read.error
        expect HostConfigError:
          discard readHostConfig(file)
        setMode(file, 0o644)
        check readHostConfig(file).ignoredReason == ""

    test "a folder is judged for writing before anything is made in it":
      let open = root / "open-folder"
      createDir(open)
      setMode(open, 0o777)
      check (open & " may be changed by its group or others") in
        hostFolderRefusal(open, readerNamedIt = true)
      # A sticky folder this account owns: refused for writing, by the read
      # rule already (only root's sticky folders pass it).
      let sticky = root / "sticky-write"
      createDir(sticky)
      setMode(sticky, 0o1777)
      if selfUid == 0:
        skip()
      else:
        check (sticky & " may be changed by its group or others") in
          hostFolderRefusal(sticky, readerNamedIt = true)
      check hostFolderRefusal(root / "private", readerNamedIt = true) == ""
      createSymlink(open, root / "private" / "to-open")
      check (open & " may be changed by its group or others") in
        hostFolderRefusal(root / "private" / "to-open", readerNamedIt = true)
      check "is not a directory" in hostFolderRefusal(
        root / "private" / "runquotad.toml", readerNamedIt = true)
      # The host's own rule trusts root alone: this account's folder fails.
      check (" is owned by uid " & $selfUid) in
        hostFolderRefusal(root / "private", readerNamedIt = false)

    test "a sticky folder root owns may be read through, not written in":
      # /tmp: root's, 1777. A file in a folder below it may be read; a file
      # may not be MADE in /tmp itself, where every account makes entries.
      var st: Stat
      if lstat("/tmp", st) != 0 or st.st_uid != 0 or
          (int(st.st_mode) and 0o1777) != 0o1777:
        # macOS: /tmp is a link (to /private/tmp), not the folder itself.
        skipBecause("/tmp is not itself a folder root owns with mode 1777")
      else:
        check posixHostFolderJudged("/tmp", [0'u32, selfUid]).refusal ==
          "/tmp lets its group or others make entries in it (mode 1777)"
        check posixHostFolderJudged(root / "private",
          [0'u32, selfUid]).refusal == ""

    test "the folder written in is the very folder judged":
      let dir = root / "write-swap"
      createDir(dir)
      setMode(dir, 0o755)
      let other = root / "write-other"
      createDir(other)
      setMode(other, 0o755)
      expect HostFileWriteError:
        var folder = openHostFolder(dir, readerNamedIt = true,
          proc () {.gcsafe.} =
          {.cast(gcsafe).}:
            moveDir(dir, root / "write-away")
            moveDir(other, dir))
        folder.close()
      check toSeq(walkDir(dir)).len == 0

    test "the write follows no link and leaves no other name behind":
      let dir = root / "write"
      createDir(dir)
      setMode(dir, 0o755)
      let file = dir / "runquotad.toml"
      let elsewhere = root / "elsewhere.txt"
      writeFile(elsewhere, "untouched\n")
      # A link where the file goes: refused, its target untouched.
      createSymlink(elsewhere, file)
      expect HostConfigError:
        writeHostConfigAtomically(file, Budget)
      check readFile(elsewhere) == "untouched\n"
      check symlinkExists(file)
      removeFile(file)
      # Written: 0644 whatever the umask, and nothing but the file is left.
      let old = umask(Mode(0o077))
      writeHostConfigAtomically(file, Budget)
      writeHostConfigAtomically(file, Budget & "\n")
      discard umask(old)
      var st: Stat
      check stat(file.cstring, st) == 0
      check (int(st.st_mode) and 0o777) == 0o644
      check readFile(file) == Budget & "\n"
      var names: seq[string] = @[]
      for kind, entry in walkDir(dir, relative = true):
        names.add(entry)
      check names == @["runquotad.toml"]
      # Into a folder others may make entries in: refused, nothing made.
      let open = root / "write-open"
      createDir(open)
      setMode(open, 0o777)
      expect HostConfigError:
        writeHostConfigAtomically(open / "runquotad.toml", Budget)
      check toSeq(walkDir(open)).len == 0

    test "the new file is made, never opened: a name already there fails the write":
      # The name is random, so nobody can know it; were it known, a link or
      # a file there must fail the write and be left as it is.
      let dir = root / "made"
      createDir(dir)
      setMode(dir, 0o755)
      let elsewhere = root / "made-elsewhere.txt"
      writeFile(elsewhere, "untouched\n")
      createSymlink(elsewhere, dir / ".planted")
      var folder = openHostFolder(dir, readerNamedIt = true)
      expect HostFileWriteError:
        folder.replaceFileIn("runquotad.toml", Budget, tempName = ".planted")
      folder.close()
      check readFile(elsewhere) == "untouched\n"
      check symlinkExists(dir / ".planted")
      check not fileExists(dir / "runquotad.toml")

    test "the lock and the new file are made in the folder judged, not by its name":
      let dir = root / "by-fd"
      createDir(dir)
      setMode(dir, 0o755)
      var folder = openHostFolder(dir, readerNamedIt = true)
      # The judged folder moves away and another takes its name.
      moveDir(dir, root / "by-fd-judged")
      createDir(dir)
      setMode(dir, 0o755)
      let lock = openLockIn(folder, ".runquotad.toml.lock")
      discard posix.close(lock)
      folder.replaceFileIn("runquotad.toml", Budget)
      folder.close()
      check fileExists(root / "by-fd-judged" / "runquotad.toml")
      check fileExists(root / "by-fd-judged" / ".runquotad.toml.lock")
      check toSeq(walkDir(dir)).len == 0

    test "the edit lock follows no link and must be a file":
      let dir = root / "lock"
      createDir(dir)
      setMode(dir, 0o755)
      let file = dir / "runquotad.toml"
      createSymlink(root / "lock-made-elsewhere", hostConfigEditLockPath(file))
      expect HostConfigError:
        var lock = acquireHostConfigEditLock(file)
        lock.release()
      check not fileExists(root / "lock-made-elsewhere")
      removeFile(hostConfigEditLockPath(file))
      createDir(hostConfigEditLockPath(file))
      expect HostConfigError:
        var lock = acquireHostConfigEditLock(file)
        lock.release()
      # A FIFO opens for reading and writing: only the kind check refuses it.
      removeDir(hostConfigEditLockPath(file))
      doAssert mkfifo(cstring(hostConfigEditLockPath(file)), Mode(0o644)) == 0
      expect HostConfigError:
        var lock = acquireHostConfigEditLock(file)
        lock.release()

    test "a missing file is the empty file, not an ignored one":
      let host = readHostConfig(root / "private" / "absent.toml")
      check host.ignoredReason == ""
      check host.memoryBytes.isNone

    removeDir(root)

converter judged(security: DirectorySecurity): HostObjectSecurity =
  ## The pure cases give the rule a folder's or file's owner and DACL; none
  ## of them is a reparse point unless the case says so.
  hostObject(security)

suite "a Windows host file and its folder (pure rule)":
  const
    NetworkService = "S-1-5-20"
    Users = "S-1-5-32-545"
    Admins = SidAdministrators
  proc security(owner: string; aces: seq[AceEntry]): DirectorySecurity {.
      gcsafe, raises: [].} =
    DirectorySecurity(readable: true, ownerSid: owner, hasDacl: true,
      aces: aces)
  proc adminOnly(): DirectorySecurity {.gcsafe, raises: [].} = security(Admins, @[
    AceEntry(kind: akAllow, mask: 0x001F01FF'u32, sid: SidLocalSystem),
    AceEntry(kind: akAllow, mask: 0x001F01FF'u32, sid: Admins),
    AceEntry(kind: akAllow, mask: 0x001200A9'u32, sid: Users)])
  proc jobsWrite(): DirectorySecurity {.gcsafe, raises: [].} = security(Admins, @[
    AceEntry(kind: akAllow, mask: 0x001F01FF'u32, sid: Admins),
    AceEntry(kind: akAllow, mask: 0x001F01FF'u32, sid: NetworkService)])
  const path = r"C:\Program Files\runquota\etc\runquotad.toml"
  const folder = r"C:\Program Files\runquota\etc"

  test "a link (reparse point) on the path is refused, whoever owns it":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      hostObject(adminOnly(), reparsePoint = p == folder)
    check windowsHostFileRefusal(path, read, "") ==
      folder & ": it is a reparse point (a junction or symbolic link)"
    let fileLink = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      hostObject(adminOnly(), reparsePoint = p == path)
    check windowsHostFileRefusal(path, fileLink, "") ==
      path & ": it is a reparse point (a junction or symbolic link)"

  test "a grant to change attributes or extended attributes is refused":
    for right in [0x0010'u32, 0x0100]:
      checkpoint $right
      let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
        if p == path:
          var file = adminOnly()
          file.aces.add(AceEntry(kind: akAllow, mask: right, sid: Users))
          file
        else: adminOnly()
      check (path & ": it lets " & Users & " change it") in
        windowsHostFileRefusal(path, read, "")
    # Reading them is not a change.
    check hostObjectRefusal(adminOnly(), [Admins, SidLocalSystem]) == ""

  test "an administrators' file in an administrators' folder is read":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      adminOnly()
    check windowsHostFileRefusal(path, read, "S-1-5-21-1-2-3-1001") == ""

  test "a folder others than administrators may change is refused":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == folder: jobsWrite() else: adminOnly()
    let refusal = windowsHostFileRefusal(path, read, "S-1-5-21-1-2-3-500")
    check refusal.startsWith(folder & ": it lets " & NetworkService)

  test "a file the reader names itself may be its own account's":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == folder: jobsWrite() else: adminOnly()
    check windowsHostFileRefusal(path, read, NetworkService) == ""

  test "a folder another account may change in the middle of the path is refused":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == r"C:\Program Files\runquota": jobsWrite() else: adminOnly()
    check windowsHostFileRefusal(path, read, "") ==
      r"C:\Program Files\runquota: it lets " & NetworkService &
      " change it (access mask 0x001F01FF)"

  test "every folder up to the drive root is judged, the root is not":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p.len <= 3: jobsWrite() else: adminOnly()
    check windowsHostFileRefusal(path, read, "") == ""
    let programFiles = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == r"C:\Program Files": jobsWrite() else: adminOnly()
    check windowsHostFileRefusal(path, programFiles, "").startsWith(
      r"C:\Program Files: ")
    # ProgramData is judged like any folder: its stock rights refuse it.
    let programData = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == r"C:\ProgramData": jobsWrite() else: adminOnly()
    check windowsHostFileRefusal(r"C:\ProgramData\x\runquotad.toml",
      programData, "").startsWith(r"C:\ProgramData: ")
    check windowsHostFileRefusal(r"C:\runquotad.toml", read, "") ==
      r"C:\runquotad.toml is not in a folder below the drive root"

  # Program Files' stock entries, as an administrator's folder has them:
  # inherit-only grants (object, container, inherit-only = 0x0B) to SYSTEM,
  # Administrators and CREATOR OWNER, and read to Users.
  proc programFilesLike(extra: seq[AceEntry] = @[]): DirectorySecurity {.
      gcsafe, raises: [].} =
    security(SidTrustedInstaller, @[
      AceEntry(kind: akAllow, mask: 0x001F01FF'u32, sid: SidTrustedInstaller),
      AceEntry(kind: akAllow, mask: 0x001301BF'u32, sid: SidLocalSystem),
      AceEntry(kind: akAllow, flags: 0x0B, mask: 0x10000000'u32,
        sid: SidLocalSystem),
      AceEntry(kind: akAllow, mask: 0x001301BF'u32, sid: Admins),
      AceEntry(kind: akAllow, flags: 0x0B, mask: 0x10000000'u32, sid: Admins),
      AceEntry(kind: akAllow, mask: 0x001200A9'u32, sid: Users),
      AceEntry(kind: akAllow, flags: 0x0B, mask: 0xA0000000'u32, sid: Users),
      AceEntry(kind: akAllow, flags: 0x0B, mask: 0x10000000'u32,
        sid: SidCreatorOwner)] & extra)

  test "Program Files' stock rights pass, CREATOR OWNER's inherit-only grant included":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      programFilesLike()
    check windowsHostFileRefusal(path, read, "") == ""

  test "an explicit grant of a changing right on the file is refused":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == path:
        programFilesLike(@[AceEntry(kind: akAllow, mask: 0x00000002'u32,
          sid: Users)])
      else: programFilesLike()
    check windowsHostFileRefusal(path, read, "") ==
      path & ": it lets " & Users & " change it (access mask 0x00000002)"

  test "an inheritable grant of a changing right on a folder above is refused":
    # Applies only to what is created below it, yet refused: the file or a
    # folder made there later would carry it.
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == r"C:\Program Files\runquota":
        programFilesLike(@[AceEntry(kind: akAllow, flags: 0x0B,
          mask: 0x10000000'u32, sid: Users)])
      else: programFilesLike()
    check windowsHostFileRefusal(path, read, "") ==
      r"C:\Program Files\runquota: it lets " & Users &
      " change it (access mask 0x10000000)"

  test "an inheritable write grant on the top folder is refused":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == r"C:\Program Files":
        programFilesLike(@[AceEntry(kind: akAllow, flags: 0x03,
          mask: 0x00000004'u32, sid: "S-1-5-11")])
      else: programFilesLike()
    check windowsHostFileRefusal(path, read, "").startsWith(
      r"C:\Program Files: it lets S-1-5-11")

  test "a folder that exists with another owner is refused":
    # Its rights look like an administrator's; its owner is not one.
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == folder:
        var made = adminOnly()
        made.ownerSid = "S-1-5-21-1-2-3-1001"
        made
      else: adminOnly()
    check windowsHostFileRefusal(path, read, "") ==
      folder & ": it is owned by S-1-5-21-1-2-3-1001"

  test "a file at the earlier path is named, never read":
    const earlier = r"C:\ProgramData\runquota\runquotad.toml"
    check earlierHostConfigNoticeFor(earlier, path, false) == ""
    check earlierHostConfigNoticeFor("", path, true) == ""
    let notice = earlierHostConfigNoticeFor(earlier, path, true)
    check notice.startsWith(earlier & " is NOT READ: ")
    check ("the host's settings belong in " & path) in notice
    check "unless" notin notice

  test "a new file's folder is judged by the same rule":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == r"C:\Program Files\runquota": jobsWrite() else: adminOnly()
    check windowsHostFolderRefusal(r"C:\Program Files\other", read, "") == ""
    check windowsHostFolderRefusal(folder, read, "").startsWith(
      r"C:\Program Files\runquota: ")
    check windowsHostFolderRefusal(r"C:\", read, "").len > 0

  test "a file owned by another account is refused":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == path: security(NetworkService, @[]) else: adminOnly()
    check windowsHostFileRefusal(path, read, "S-1-5-21-1-2-3-500") ==
      path & ": it is owned by " & NetworkService

suite "another spelling of the host's Windows path (pure rule)":
  const host = r"C:\Program Files\runquota\etc\runquotad.toml"

  test "case, separators, dots and the long-path prefix name the same path":
    for other in [r"c:\program files\RUNQUOTA\etc\runquotad.toml",
        "C:/Program Files/runquota/etc/runquotad.toml",
        r"C:\Program Files\\runquota\.\etc\runquotad.toml",
        r"C:\Program Files\runquota\bin\..\etc\runquotad.toml",
        r"\\?\C:\Program Files\runquota\etc\runquotad.toml",
        r"C:\..\Program Files\runquota\etc\runquotad.toml"]:
      check sameWindowsPath(other, host)

  test "another file, folder or drive is another path":
    for other in [r"C:\Program Files\runquota\etc\runquotad.toml.old",
        r"C:\Program Files\runquota\runquotad.toml",
        r"D:\Program Files\runquota\etc\runquotad.toml",
        r"C:\Program Files (x86)\runquota\etc\runquotad.toml"]:
      check not sameWindowsPath(other, host)

  test "a path that is not drive-qualified is no spelling of another":
    check not sameWindowsPath(r"\Program Files\runquota\etc\runquotad.toml",
      r"\Program Files\runquota\etc\runquotad.toml")
    check not sameWindowsPath(r"runquota\etc\runquotad.toml",
      r"runquota\etc\runquotad.toml")
    check not sameWindowsPath(r"\\server\share\runquotad.toml", host)

suite "a macOS access list beside the mode (pure rule)":
  const
    writeData = 1'u32 shl 2
    deleteRight = 1'u32 shl 4
    deleteChild = 1'u32 shl 6
    writeSecurity = 1'u32 shl 12
    readData = 1'u32 shl 1
    search = 1'u32 shl 3

  test "no list, or only deny entries, passes":
    check macAclRefusal("/etc/runquota", []) == ""
    check macAclRefusal("/Users", [MacAclEntry(allow: false,
      rights: deleteRight)]) == ""

  test "an allow entry that only reads or searches passes":
    check macAclRefusal("/etc/runquota", [MacAclEntry(allow: true,
      rights: readData or search)]) == ""

  test "an allow entry with a right that changes the name is refused":
    for right in [writeData, deleteRight, deleteChild, writeSecurity]:
      check macAclRefusal("/etc/runquota", [MacAclEntry(allow: false,
        rights: right), MacAclEntry(allow: true, rights: readData or
        right)]) == "/etc/runquota has an access list entry that lets an " &
        "account change it"

  test "every right the rule names is one that changes the name":
    # Eight: write data, delete, append data, delete a child, write
    # attributes, write extended attributes, write the list, change owner.
    var count = 0
    for bit in 0 .. 31:
      if (macAclChangeRights and (1'u32 shl bit)) != 0:
        inc count
    check count == 8
    check macAclChangeRights == 0x3574'u32
    check (macAclChangeRights and (readData or search)) == 0

  when defined(posix):
    test "a list walk that stops on an error, not at its end, is refused":
      # The walk ends when acl_get_entry returns -1: with EINVAL that is the
      # end of the list, and the list is judged; with any other error the
      # rest of the list was never seen, and the file is refused.
      check macAclListEnd(EINVAL) == ""
      for failure in [ENOMEM, EBADF, EIO, cint(0)]:
        check macAclListEnd(failure).len > 0

when defined(macosx):
  # The real calls on real lists, made with chmod +a: a walk that took the
  # list's end for a failure would refuse every file that has a list.
  import std/osproc

  suite "a macOS access list, read from a real file":
    let root = createTempDir("runquota-acl-", "")

    proc saidIfCutShort(path, error: string) =
      ## A real list that reads as a failure is the one way this suite goes
      ## red if macOS does NOT end a list with -1 and EINVAL: say so, loudly.
      if error.len > 0:
        checkpoint("READ ERROR on a real access list of " & path & ": " &
          error & ". macAclListEnd takes EINVAL as the end of a list; if " &
          "this host ends lists otherwise, every file with a list is refused")

    proc withEntry(name, entry: string): string =
      result = root / name
      writeFile(result, "")
      if entry.len > 0:
        let made = execCmdEx("/bin/chmod +a " & quoteShell(entry) & " " &
          quoteShell(result))
        doAssert made.exitCode == 0, "chmod +a: " & made.output

    test "a file without a list reads as none":
      let found = readMacAcl(withEntry("plain", ""))
      check found.error == ""
      check found.entries.len == 0

    test "a list is read to its end, and its entries are judged":
      let denied = withEntry("denied", "everyone deny delete")
      let found = readMacAcl(denied)
      saidIfCutShort(denied, found.error)
      check found.error == ""
      check found.entries.len == 1 and not found.entries[0].allow
      check macAclRefusal(denied, found.entries) == ""
      let open = withEntry("open", "everyone allow write")
      let other = readMacAcl(open)
      saidIfCutShort(open, other.error)
      check other.error == ""
      check other.entries.len == 1 and other.entries[0].allow
      check macAclRefusal(open, other.entries) != ""

    # The deny entry keeps the file from being deleted: lists off, then out.
    for name in ["plain", "denied", "open"]:
      discard execCmdEx("/bin/chmod -N " & quoteShell(root / name))
    removeDir(root)

when defined(windows):
  # NATIVE Windows only: the writer's real calls. Run on a Windows host; the
  # host-file case needs an elevated run (an owner other than the maker's).
  suite "the Windows writer, natively":
    let root = createTempDir("runquota-host-file-", "")

    test "a folder at the edit lock's name is refused":
      let file = root / "lock" / "runquotad.toml"
      createDir(root / "lock")
      # The folder itself passes, so a refusal below is the lock's own.
      check hostFolderRefusal(root / "lock", readerNamedIt = true) == ""
      createDir(hostConfigEditLockPath(file))
      expect HostConfigError:
        var lock = acquireHostConfigEditLock(file)
        lock.release()

    test "a write replaces the file and leaves nothing else":
      let dir = root / "write"
      createDir(dir)
      let folder = HostFolder(path: dir, adminOwner: false)
      folder.replaceFileIn("runquotad.toml", Budget)
      folder.replaceFileIn("runquotad.toml", Budget & "\n")
      check readFile(dir / "runquotad.toml") == Budget & "\n"
      var names: seq[string] = @[]
      for kind, entry in walkDir(dir, relative = true):
        names.add(entry)
      check names == @["runquotad.toml"]

    test "another spelling of the host's path is the host's own path":
      let other = hostConfigPath.toUpperAscii.replace('\\', '/')
      check isHostsOwnConfigPath(other)
      check not isHostsOwnConfigPath(hostConfigPath & ".old")

    test "the host's own file is made with an administrators' owner and rights":
      let dir = root / "host"
      createDir(dir)
      let folder = HostFolder(path: dir, adminOwner: true)
      var made = true
      try:
        folder.replaceFileIn("runquotad.toml", Budget)
      except HostFileWriteError as e:
        # Not elevated: no owner but the maker's. Any other failure fails.
        check "(run it as an administrator)" in e.msg
        made = false
      if not made:
        skip()
      else:
        let written = readPathSecurity(dir / "runquotad.toml")
        check written.security.ownerSid == SidAdministrators
        check hostObjectRefusal(written, @trustedPrincipals) == ""
