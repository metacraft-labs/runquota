## The rule that decides whether a Windows directory, and every directory
## above it, can be changed only by the system's own principals
## (`runquota_core/directory_trust`).
##
## The rule is a pure function of a directory's owner and DACL, so it is
## checked here on every host. The DACLs below are written out as
## `DirectorySecurity` values in the shape `readDirectorySecurity` returns
## for real directories; the stock ones are those of a default Windows
## installation (`icacls C:\`, `icacls "C:\Program Files"`).
##
## ONE FAKE, AND WHY. `directoryChainRefusal` takes the reader as a
## parameter, and the chain cases pass a table of those values instead of
## `readDirectorySecurity`, which reads real ACLs and exists only on
## Windows. What is under test is the walk and the rule, not the Win32
## call; `t_sqlite_library_search_windows` covers the real reader on a
## Windows host, and so do the cases below that exist only there.

import std/[strutils, tables, unittest]
when defined(windows):
  import std/[os, osproc, tempfiles]
  import ../support/reasoned_skip

import runquota_core/directory_trust

const
  SidUsers = "S-1-5-32-545"
  SidAuthenticatedUsers = "S-1-5-11"
  SidSomeUser = "S-1-5-21-1-2-3-1001"
  readExecute = 0x001200A9'u32
  modify = 0x001301BF'u32
  fullControl = 0x001F01FF'u32
  containerInherit = 0x02'u8
  objectInherit = 0x01'u8

proc allow(sid: string; mask: uint32; flags = 0'u8): AceEntry =
  AceEntry(kind: akAllow, sid: sid, mask: mask, flags: flags)

proc protectedDir(owner = SidTrustedInstaller;
                  extra: seq[AceEntry] = @[]): DirectorySecurity =
  ## A directory like ``C:\Program Files``: full control for the system's
  ## principals, read and execute for users, CREATOR OWNER on inherit-only.
  DirectorySecurity(readable: true, ownerSid: owner, hasDacl: true,
    aces: @[allow(SidTrustedInstaller, fullControl),
            allow(SidLocalSystem, fullControl),
            allow(SidAdministrators, fullControl),
            allow(SidUsers, readExecute),
            allow(SidCreatorOwner, 0x10000000'u32,
              InheritOnlyAce or containerInherit or objectInherit)] & extra)

proc stockVolumeRoot(): DirectorySecurity =
  ## ``C:\`` as Windows installs it: Authenticated Users may create a
  ## folder in it (``FILE_ADD_SUBDIRECTORY``, this folder only).
  protectedDir(SidTrustedInstaller,
    @[allow(SidAuthenticatedUsers, 0x00000004'u32),
      allow(SidAuthenticatedUsers, modify,
        InheritOnlyAce or containerInherit or objectInherit)])

var acls: Table[string, DirectorySecurity]
  ## The fixture the chain cases read through ``fromTable``.

proc fromTable(path: string): DirectorySecurity {.gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    acls.getOrDefault(path, DirectorySecurity(readable: false,
      error: "no such directory in the fixture"))

suite "well-known principals":
  test "TrustedInstaller is the SID Windows computes for that service":
    # The directories below are built from the module's own constant, so a
    # wrong value there goes unseen in them. This is the value written out a
    # second time, as `sc.exe showsid TrustedInstaller` prints it.
    check SidTrustedInstaller ==
      "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"

  when defined(windows):
    test "TrustedInstaller owns the system directory of this host":
      let security = readDirectorySecurity(getEnv("SystemRoot") / "System32")
      checkpoint security.error
      check security.readable
      check security.ownerSid == SidTrustedInstaller

    test "the system directory and a library in it pass the rule":
      let system = getEnv("SystemRoot") / "System32"
      for path in [system, system / "kernel32.dll"]:
        checkpoint path
        check directoryTrustRefusal(readDirectorySecurity(path)) == ""

    test "a junction is read as one, not as the directory it leads to":
      let work = createTempDir("rq-directory-trust-", "")
      let target = work / "target"
      let link = work / "link"
      createDir(target)
      let made = execCmdEx("cmd.exe /d /c mklink /J " & quoteShell(link) &
        " " & quoteShell(target))
      checkpoint made.output
      require made.exitCode == 0
      let linkSecurity = readDirectorySecurity(link)
      let targetSecurity = readDirectorySecurity(target)
      # `rmdir` first: it removes the junction and leaves its target alone.
      let removed = execCmdEx("cmd.exe /d /c rmdir " & quoteShell(link))
      checkpoint removed.output
      require removed.exitCode == 0
      removeDir(work)
      checkpoint linkSecurity.error & targetSecurity.error
      check linkSecurity.readable
      check linkSecurity.reparsePoint
      check "reparse point" in directoryTrustRefusal(linkSecurity)
      check targetSecurity.readable
      check not targetSecurity.reparsePoint

    test "a symbolic link to a file is read as one, not as the file":
      let work = createTempDir("rq-directory-trust-", "")
      let target = work / "target.dll"
      let link = work / "link.dll"
      writeFile(target, "")
      let made = execCmdEx("cmd.exe /d /c mklink " & quoteShell(link) & " " &
        quoteShell(target))
      if made.exitCode != 0:
        removeDir(work)
        skipBecause("this account may not create symbolic links: " &
          made.output.strip())
      else:
        let linkSecurity = readDirectorySecurity(link)
        let targetSecurity = readDirectorySecurity(target)
        # Deletes the link, not the file it leads to.
        removeFile(link)
        removeDir(work)
        checkpoint linkSecurity.error & targetSecurity.error
        check linkSecurity.readable
        check "reparse point" in directoryTrustRefusal(linkSecurity)
        check targetSecurity.readable
        check not targetSecurity.reparsePoint

suite "directory trust rule":
  test "a directory only the system can change is trusted":
    check directoryTrustRefusal(protectedDir()) == ""
    check directoryTrustRefusal(protectedDir(SidAdministrators)) == ""
    check directoryTrustRefusal(protectedDir(SidLocalSystem)) == ""

  test "a directory owned by an ordinary user is not":
    let refusal = directoryTrustRefusal(protectedDir(SidSomeUser))
    check ("owned by " & SidSomeUser) in refusal

  test "a reparse point fails, whoever owns it":
    for owner in trustedPrincipals:
      var link = protectedDir(owner)
      link.reparsePoint = true
      check "reparse point" in directoryTrustRefusal(link)

  test "each right that changes a directory, granted to a user, fails it":
    for right in [0x2'u32, 0x4, 0x10, 0x40, 0x100, 0x10000, 0x40000,
                  0x80000, 0x2000000, 0x10000000, 0x40000000]:
      checkpoint $right
      check directoryTrustRefusal(protectedDir(
        extra = @[allow(SidUsers, right)])).len > 0

  test "read and execute for users does not fail it":
    check directoryTrustRefusal(protectedDir(
      extra = @[allow(SidAuthenticatedUsers, readExecute)])) == ""

  test "CREATOR OWNER is accepted only on an inherit-only entry":
    check directoryTrustRefusal(protectedDir(
      extra = @[allow(SidCreatorOwner, fullControl)])).len > 0

  test "an entry whose principal is not read fails it if it grants a change":
    check directoryTrustRefusal(protectedDir(
      extra = @[AceEntry(kind: akOpaqueAllow, mask: 0x2)])).len > 0
    check directoryTrustRefusal(protectedDir(
      extra = @[AceEntry(kind: akOpaqueAllow, mask: readExecute)])) == ""

  test "a deny entry neither grants nor removes trust":
    check directoryTrustRefusal(protectedDir(
      extra = @[AceEntry(kind: akDeny, sid: SidUsers, mask: 0x2)])) == ""

  test "a NULL DACL and an unreadable directory fail":
    var nullDacl = protectedDir()
    nullDacl.hasDacl = false
    check "no DACL" in directoryTrustRefusal(nullDacl)
    check directoryTrustRefusal(DirectorySecurity(readable: false,
      error: "denied")).len > 0

  test "the stock volume root fails":
    check SidAuthenticatedUsers in directoryTrustRefusal(stockVolumeRoot())

suite "directory chain":
  test "the chain runs from the directory up to and including the root":
    check windowsDirectoryChain(r"C:\Program Files\RunQuota\bin") ==
      @[r"C:\Program Files\RunQuota\bin", r"C:\Program Files\RunQuota",
        r"C:\Program Files", r"C:\"]
    check windowsDirectoryChain(r"D:\") == @[r"D:\"]
    check windowsDirectoryChain("C:/a//b/") == @[r"C:\a\b", r"C:\a", r"C:\"]

  test "a path that is not drive-qualified, or climbs, has no chain":
    for path in ["", "relative", r"\\host\share\dir", r"C:dir", r"C:\a\..\b"]:
      checkpoint path
      check windowsDirectoryChain(path).len == 0
      check directoryChainRefusal(path,
        proc (p: string): DirectorySecurity {.gcsafe, raises: [].} =
        protectedDir()).len > 0

  test "every directory up to the root trusted: the chain is trusted":
    acls = {r"D:\Tools\bin": protectedDir(), r"D:\Tools": protectedDir(),
            r"D:\": protectedDir()}.toTable
    check directoryChainRefusal(r"D:\Tools\bin", fromTable) == ""

  test "the stock root of C: fails every directory below it":
    acls = {r"C:\Program Files\RunQuota\bin": protectedDir(),
            r"C:\Program Files\RunQuota": protectedDir(),
            r"C:\Program Files": protectedDir(),
            r"C:\": stockVolumeRoot()}.toTable
    let refusal = directoryChainRefusal(r"C:\Program Files\RunQuota\bin",
      fromTable)
    check refusal.len > 0
    check refusal.startsWith(r"C:\: ")

  test "a writable directory in the middle names that directory":
    acls = {r"D:\Tools\bin": protectedDir(),
            r"D:\Tools": protectedDir(extra = @[allow(SidUsers, modify)]),
            r"D:\": protectedDir()}.toTable
    let refusal = directoryChainRefusal(r"D:\Tools\bin", fromTable)
    check refusal.startsWith(r"D:\Tools: ")

  test "a reparse point in the middle names that directory":
    # Each entry is the system's own: only the link itself is the reason.
    var link = protectedDir()
    link.reparsePoint = true
    acls = {r"D:\Tools\bin": protectedDir(), r"D:\Tools": link,
            r"D:\": protectedDir()}.toTable
    let refusal = directoryChainRefusal(r"D:\Tools\bin", fromTable)
    check refusal.startsWith(r"D:\Tools: ")
    check "reparse point" in refusal
