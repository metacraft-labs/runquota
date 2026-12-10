## Two (and more) real accounts for the class-socket tests: one the class
## socket permits and one it refuses, with the daemon running as a third.
##
## THE TESTS NEED THE KERNEL TO DECIDE. Who may claim a class is the access
## check `connect(2)` makes on the class socket, so a test of it must run
## processes under DIFFERENT credentials -- a member of the socket's group
## and a non-member -- against a daemon whose account is neither. Nothing
## here simulates that check; this module only arranges the credentials.
##
## THE PLATFORM-SPECIFIC STEP IS THIS FILE, AND ONLY THIS FILE. The scenario
## (`tests/integration/t_class_sockets.nim`) calls `accountsUnavailable`,
## `enterAccountsHost`, `prepareAccounts` and `startAs`; a platform supplies
## them. The macOS and Windows variants (local test users created and
## removed by the test, or a VM guest) implement the same four procs.
##
## LINUX: A USER NAMESPACE WITH SUBORDINATE IDS. The test re-executes itself
## under `unshare --user --mount` with this user mapped to root and its
## `/etc/subuid` / `/etc/subgid` range mapped to ids 1 to 65535
## (`newuidmap(1)`). Inside, ids 1001-1003 are real, distinct kernel
## credentials (host ids in the subordinate range), the namespace's root may
## `chown` to them and switch to them (`setpriv(1)`), and the kernel's
## permission checks on a socket -- owner, group, supplementary groups, mode
## -- are exactly the ones a host with those accounts makes. `/etc/passwd`
## and `/etc/group` are bind-mounted over with the test's accounts inside the
## private mount namespace, so names (`ci`, `member`) resolve as on a real
## host; nothing outside the namespace sees them. No root and no persistent
## change on the host: the namespace ends with the test.
## `newuidmap(1)` refuses a process whose real gid is not its account's
## primary group, so when it differs (`sg`, `newgrp`, a session started with
## another gid) `unshare` is started under `sg <primary group>`, through
## `user_namespaces.underPrimaryGroup` as every subordinate-id mapping is.
##
## NSCD IS HIDDEN TOO. glibc asks the name service cache daemon before it
## reads `/etc/group`, and a host's nscd (the NixOS default,
## `services.nscd`) answers from the HOST's files, which the bind mount
## does not reach: `getent group ci` then finds nothing although
## `/etc/group` lists it, and the daemon refuses `socket-group = "ci"`. So
## an empty directory is bind-mounted over each nscd socket directory that
## exists (`/run/nscd`, `/var/run/nscd`); glibc finds no socket and reads
## the files, as on a host without nscd. `prepareAccounts` then checks, in
## this process, that every account and group resolves by name and number,
## so a lookup source the mount does not reach fails the scenario naming
## it rather than as a daemon that "names no group".
##
## Accounts, as the scenario expects them on every platform:
##
## | name       | uid  | groups                         |
## |------------|------|--------------------------------|
## | `rqd`      | 1001 | `rqd` (1001, primary), `rqgrp`, `ci` |
## | `member`   | 1002 | `member` (primary), `rqgrp`, `ci`, `gputeam` |
## | `outsider` | 1003 | `outsider` (primary), `rqgrp`  |
##
## `rqgrp` (1500) is the rendezvous group (everyone may reach the daemon),
## `ci` (2000) the class's group, `gputeam` (2001) a group the daemon's
## account is NOT in.

import std/[os, osproc, streams, strtabs, strutils]

import user_namespaces

when defined(linux):
  import std/posix
  import host_true_command

type
  Account* = object
    name*: string
    uid*: int
    gid*: int
    groups*: seq[int]
      ## Supplementary groups, primary included.

const
  RqdAccount* = Account(name: "rqd", uid: 1001, gid: 1001,
    groups: @[1001, 1500, 2000])
  MemberAccount* = Account(name: "member", uid: 1002, gid: 1002,
    groups: @[1002, 1500, 2000, 2001])
  OutsiderAccount* = Account(name: "outsider", uid: 1003, gid: 1003,
    groups: @[1003, 1500])
  RootAccount* = Account(name: "root", uid: 0, gid: 0, groups: @[0])
    ## The accounts host's root, for a daemon that runs as root.
  RendezvousGroup* = (name: "rqgrp", gid: 1500)
  ClassGroup* = (name: "ci", gid: 2000)
  ForeignGroup* = (name: "gputeam", gid: 2001)
  InsideEnvVar* = "RUNQUOTA_TEST_ACCOUNTS_INSIDE"
    ## Set in the re-executed test: it is inside the accounts host.

proc accountsPlatform*(): string =
  ## What `prepareAccounts` arranges the accounts with, for the test's
  ## report of where it ran.
  when defined(linux): "linux (user namespace, subordinate ids)"
  else: "unsupported"

when defined(linux):
  proc subordinateRange(file, user: string; uid: int): tuple[start, count: int] =
    ## The first range `file` (`/etc/subuid`) grants `user` (or `uid`).
    result = (start: -1, count: 0)
    if not fileExists(file):
      return
    for line in readFile(file).splitLines():
      let fields = line.strip().split(':')
      if fields.len == 3 and (fields[0] == user or fields[0] == $uid):
        try:
          return (start: parseInt(fields[1]), count: parseInt(fields[2]))
        except ValueError:
          discard

  proc currentUserName(): string =
    let entry = getpwuid(getuid())
    if entry == nil: "" else: $entry.pw_name

  proc tool(name: string): string = hostTool(name)

proc accountsUnavailable*(): string =
  ## Why the accounts cannot be arranged here (the test is then SKIPPED,
  ## saying so), or "".
  when defined(linux):
    for name in ["unshare", "setpriv", "newuidmap", "newgidmap"]:
      if tool(name).len == 0:
        return name & " is not installed"
    let user = currentUserName()
    let uids = subordinateRange("/etc/subuid", user, int(getuid()))
    let gids = subordinateRange("/etc/subgid", user, int(getgid()))
    if uids.count < 3000 or gids.count < 3000:
      return "this user has no subordinate id range of at least 3000 ids " &
        "in /etc/subuid and /etc/subgid"
    ""
  else:
    "no two-account helper for this platform yet"

when defined(linux):
  proc runInAccountsHost(exe: string; env: StringTableRef):
      tuple[code: int, output: string] =
    ## `exe`, with `env`, as the root of a host where the accounts can
    ## exist: a user and mount namespace with this user's subordinate ids
    ## mapped. Its exit code and output.
    let user = currentUserName()
    let uids = subordinateRange("/etc/subuid", user, int(getuid()))
    let gids = subordinateRange("/etc/subgid", user, int(getgid()))
    let count = min(min(uids.count, gids.count), 65536) - 1
    var command = @[tool("unshare"), "--user", "--map-root-user",
      "--map-users=1:" & $uids.start & ":" & $count,
      "--map-groups=1:" & $gids.start & ":" & $count,
      "--setgroups=allow", "--mount", "--fork", "--",
      exe]
    # BACK TO THE ACCOUNT'S PRIMARY GROUP FIRST (`user_namespaces`): nothing
    # about the scenario depends on the gid outside the namespace, so a
    # session with another real gid runs `unshare` under `sg <primary
    # group>` rather than failing for a reason unrelated to class sockets.
    let switched = underPrimaryGroup(command)
    if switched.refused.len > 0:
      return (code: 1, output: switched.refused)
    command = switched.command
    let exe = command[0]
    let args = command[1 .. ^1]
    let process = startProcess(exe, args = args,
      env = env, options = {poStdErrToStdOut})
    let output = process.outputStream.readAll()
    let code = process.waitForExit()
    process.close()
    (code: code, output: output)

proc accountsHostProblem*(): string =
  ## Why the accounts host cannot be ENTERED here although its tools and id
  ## ranges exist, or "". Asked by entering it once with a command that does
  ## nothing: a host that forbids unprivileged user namespaces, or forbids
  ## writing their id maps (Ubuntu 24.04's AppArmor restriction does:
  ## "unshare: cannot open /proc/self/setgroups: Permission denied"), fails
  ## here, so the scenario reports that prerequisite by name instead of an
  ## exit status the reader must decode.
  when defined(linux):
    var env = newStringTable(modeCaseSensitive)
    for key, value in envPairs():
      env[key] = value
    let (code, output) = runInAccountsHost(trueCommand(), env)
    if code == 0: ""
    else: "unprivileged user namespaces with this user's subordinate ids " &
      "mapped cannot be entered here (unshare exited " & $code & "): " &
      output.strip()
  else:
    "no two-account helper for this platform"

proc enterAccountsHost*(scenario: string; extraEnv: openArray[(string,
                        string)] = []): tuple[code: int, output: string] =
  ## Run this test binary again, as the root of a host where the accounts
  ## can exist, with `InsideEnvVar` set to `scenario`. Returns its exit code
  ## and output.
  when defined(linux):
    var env = newStringTable(modeCaseSensitive)
    for key, value in envPairs():
      env[key] = value
    env[InsideEnvVar] = scenario
    for (key, value) in extraEnv:
      env[key] = value
    runInAccountsHost(getAppFilename(), env)
  else:
    (code: 1, output: "no two-account helper for this platform")

when defined(linux):
  proc mountCall(source, target, fstype: cstring; flags: culong;
                 data: pointer): cint {.importc: "mount",
    header: "<sys/mount.h>".}
  const msBind = culong(4096)

  const NscdSocketDirs* = ["/run/nscd", "/var/run/nscd"]
    ## Where glibc's nscd client looks for the daemon's socket
    ## (`_PATH_NSCDSOCKET`, `/var/run/nscd/socket`; `/var/run` is a link to
    ## `/run` on most hosts, a directory of its own on some).

  proc bindOver(source, target: string) =
    if mountCall(source.cstring, target.cstring, nil, msBind, nil) != 0:
      raise newException(OSError, "bind-mounting " & source & " over " &
        target & ": " & $strerror(errno))

  proc hideNscd(empty: string) =
    ## Bind the empty directory `empty` over every nscd socket directory
    ## that exists here, once per real directory.
    var hidden: seq[string] = @[]
    for dir in NscdSocketDirs:
      if not dirExists(dir):
        continue
      let real = expandFilename(dir)
      if real in hidden:
        continue
      bindOver(empty, real)
      hidden.add(real)

  proc resolutionProblems*(): seq[string] =
    ## Every account and group of the table above that does not resolve, by
    ## name, to its number through the C library (NSS, as the daemon and
    ## `setpriv` look them up). Empty when all do.
    for account in [RqdAccount, MemberAccount, OutsiderAccount]:
      let entry = getpwnam(account.name.cstring)
      if entry == nil:
        result.add("user " & account.name & " does not resolve")
      elif int(entry.pw_uid) != account.uid:
        result.add("user " & account.name & " resolves to uid " &
          $entry.pw_uid & ", not " & $account.uid)
    for (name, gid) in [RendezvousGroup, ClassGroup, ForeignGroup,
                        (name: "member", gid: 1002)]:
      let entry = getgrnam(name.cstring)
      if entry == nil:
        result.add("group " & name & " does not resolve")
      elif int(entry.gr_gid) != gid:
        result.add("group " & name & " resolves to gid " & $entry.gr_gid &
          ", not " & $gid)

const PrivateTmpEnvVar* = "RUNQUOTA_TEST_ACCOUNTS_TMP"
  ## A directory to stand in for `/tmp` inside the accounts host
  ## (`usePrivateTmp`). Unset: the host's `/tmp`.

proc usePrivateTmp*() =
  ## Inside the accounts host, when `PrivateTmpEnvVar` names a directory:
  ## bind it over `/tmp` in the host's private mount namespace, so the
  ## scenario's scratch files (copies of the binaries among them) land there
  ## and not in the machine's `/tmp`. The accounts must reach them, and
  ## their path must not cross a directory they may not search (a home
  ## directory is usually `0700`), which is why the directory is mounted at
  ## `/tmp` rather than used where it is; it is made `1777`, as `/tmp` is.
  when defined(linux):
    let source = getEnv(PrivateTmpEnvVar)
    if source.len == 0:
      return
    createDir(source)
    if posix.chmod(source.cstring, Mode(0o1777)) != 0:
      raise newException(OSError, "chmod 1777 " & source & ": " &
        $strerror(errno))
    bindOver(source, "/tmp")

proc prepareAccounts*(root: string) =
  ## Inside the accounts host: make the accounts and groups of the table
  ## above exist, by name. `root` holds the files that stand in for the
  ## account database.
  when defined(linux):
    let passwd = root / "passwd"
    let group = root / "group"
    var users = "root:x:0:0:root:/root:/bin/sh\n" &
      "nobody:x:65534:65534:nobody:/:/bin/sh\n"
    for account in [RqdAccount, MemberAccount, OutsiderAccount]:
      users.add(account.name & ":x:" & $account.uid & ":" & $account.gid &
        ":" & account.name & ":/:/bin/sh\n")
    writeFile(passwd, users)
    writeFile(group, "root:x:0:\nnobody:x:65534:\n" &
      "rqd:x:1001:\nmember:x:1002:\noutsider:x:1003:\n" &
      RendezvousGroup.name & ":x:" & $RendezvousGroup.gid &
        ":rqd,member,outsider\n" &
      ClassGroup.name & ":x:" & $ClassGroup.gid & ":rqd,member\n" &
      ForeignGroup.name & ":x:" & $ForeignGroup.gid & ":member\n")
    for path in [passwd, group]:
      setFilePermissions(path, {fpUserRead, fpUserWrite, fpGroupRead,
        fpOthersRead})
    for (source, target) in [(passwd, "/etc/passwd"), (group, "/etc/group")]:
      bindOver(source, target)
    let empty = root / "no-nscd"
    createDir(empty)
    hideNscd(empty)
    let problems = resolutionProblems()
    if problems.len > 0:
      raise newException(OSError, "the accounts do not resolve by name " &
        "after the account database was replaced: " & problems.join("; ") &
        " (a lookup source the bind mounts do not reach answers first)")
  else:
    discard root

proc chownTo*(path: string; account: Account; gid = -1) =
  ## Give `path` to `account` (and group `gid`, else its primary group).
  when defined(linux):
    if posix.chown(path.cstring, Uid(account.uid),
        Gid(if gid >= 0: gid else: account.gid)) != 0:
      raise newException(OSError, "chown " & path & ": " & $strerror(errno))
  else:
    discard path
    discard account
    discard gid

proc startAs*(account: Account; exe: string; args: openArray[string];
              env: StringTableRef): Process =
  ## Start `exe` with `account`'s uid, gid and groups, and no capabilities.
  ## Stdin, stdout and stderr are pipes (stderr merged into stdout).
  when defined(linux):
    var groups: seq[string] = @[]
    for gid in account.groups: groups.add($gid)
    var full = @["--reuid=" & $account.uid, "--regid=" & $account.gid,
      "--groups=" & groups.join(","), "--inh-caps=-all", "--", exe]
    for arg in args: full.add(arg)
    startProcess(tool("setpriv"), args = full, env = env,
      options = {poStdErrToStdOut})
  else:
    raise newException(OSError, "no two-account helper for this platform")
