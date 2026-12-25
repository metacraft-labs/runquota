## A host file that another account could have changed is ignored: every
## reader keeps the built-in defaults and says why (`host_file_trust`).
##
## Run on the real file system: each case makes a file, a folder or a link
## with the mode it is about. The trusted accounts are root and this test's
## own; the production rule's "root only" side is checked by asking for
## owners {0}, which every file this (non-root) test makes then fails.

import std/[options, os, strutils, tempfiles, unittest]

import runquota_core/directory_trust
import runquota_daemon/host_config
import runquota_daemon/host_file_trust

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

  test "a file owned by another account is refused":
    let read = proc (p: string): HostObjectSecurity {.gcsafe, raises: [].} =
      if p == path: security(NetworkService, @[]) else: adminOnly()
    check windowsHostFileRefusal(path, read, "S-1-5-21-1-2-3-500") ==
      path & ": it is owned by " & NetworkService
