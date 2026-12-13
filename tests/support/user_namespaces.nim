## WHETHER THIS HOST LETS AN UNPRIVILEGED USER CREATE A USABLE USER NAMESPACE,
## and, when it does not, a failure message that names the prerequisite and
## the remedy.
##
## Several Linux integration tests need a second kernel identity or a private
## mount: `t_class_sockets` (real accounts in a namespace with subordinate
## ids), `t_session_group_admission` (a connection from another uid),
## `t_foreign_namespace_client` (a client in its own user and pid namespace),
## `t_stats_table_on_a_full_filesystem` (a private tmpfs) and
## `t_nix_hook_holder_groups` (root over subordinate ids). They create
## those with `unshare --user`. The suite MUST NOT pass them vacuously where
## the kernel refuses, so a test that cannot have one fails, and says why.
##
## THE REFUSAL THAT MATTERS IS NOT `unshare(2)` FAILING. Ubuntu 23.10 and later
## (and so GitHub's hosted `ubuntu-24.04` and `ubuntu-24.04-arm` images) ship
## `kernel.apparmor_restrict_unprivileged_userns=1`: `unshare(CLONE_NEWUSER)`
## still succeeds, but an unconfined process gets a namespace in which it has
## no capabilities, so writing its own `uid_map` fails with `EPERM` and
## everything the test does afterwards fails for an unrelated-looking reason
## (`unshare: write failed /proc/self/uid_map: Operation not permitted`,
## `cannot open /proc/self/setgroups: Permission denied`, a peer read back as
## the overflow uid 65534). See
## https://ubuntu.com/blog/ubuntu-23-10-restricted-unprivileged-user-namespaces
## and the kernel's `Documentation/admin-guide/LSM/apparmor.rst`. The probe
## therefore asks for exactly what the tests do -- a namespace with this user
## mapped to root -- and runs a command inside it, rather than checking the
## sysctl, so a host that refuses for any other reason (a zero
## `user.max_user_namespaces`, a seccomp policy, a container runtime) is
## caught the same way.
##
## No mocks: the probe is the real `unshare(1)` on the real kernel.
##
## SUBORDINATE IDS ARE MAPPED FROM THE ACCOUNT'S PRIMARY GROUP. A namespace
## with more than this user's own ids (`--map-users=`, `--map-groups=`,
## `--map-auto`, a second range) is written by the set-user-id
## `newuidmap(1)` / `newgidmap(1)`, and shadow's `newuidmap` refuses a target
## process whose real gid is not its account's primary group ("Target process
## is owned by a different user"): a shell under `sg <group>` or `newgrp`, or
## a session whose login gives it another gid (agent sessions on the fleet run
## with gid `runquota`). `underPrimaryGroup` is the one place a test turns
## such an `unshare` command into one that runs under
## `sg <primary group>`, which needs no password, so every test that maps
## subordinate ids runs from any session of the account, and fails naming
## the prerequisite only where it cannot switch.

import std/[os, osproc, streams, strutils]

when defined(linux):
  import std/posix

  var TIOCNOTTY {.importc, header: "<sys/ioctl.h>".}: culong
    ## Give up the controlling terminal (`runWithoutTerminal`).

const
  RestrictSysctl* = "/proc/sys/kernel/apparmor_restrict_unprivileged_userns"
    ## Present only where the AppArmor restriction exists.

proc restrictionNote(): string =
  ## What the AppArmor switch reads, when the host has it.
  try:
    if fileExists(RestrictSysctl):
      let value = readFile(RestrictSysctl).strip()
      result = " kernel.apparmor_restrict_unprivileged_userns=" & value
      if value != "0":
        result.add " on this host: AppArmor gives an unconfined process a " &
          "user namespace with no capabilities. Lift it with `sudo sysctl " &
          "-w kernel.apparmor_restrict_unprivileged_userns=0` (CI does this " &
          "on the hosted images; see docs/ci.md)."
  except IOError, OSError:
    discard

proc userNamespaceUnavailable*(extraFlags: openArray[string] = []): string =
  ## "" when `unshare --user --map-root-user <extraFlags> -- true` succeeds,
  ## otherwise why not: the command's own words, the sysctl reading where the
  ## host has one, and the remedy. `extraFlags` are the other namespaces the
  ## caller also needs (`--mount`, `--pid --fork`, ...), so the probe refuses
  ## exactly when the test's own `unshare` would.
  when defined(linux):
    let unshareExe = findExe("unshare")
    if unshareExe.len == 0:
      return "unprivileged user namespaces cannot be probed: no unshare on PATH"
    var args = @["--user", "--map-root-user"]
    for flag in extraFlags: args.add flag
    args.add ["--", "true"]
    var output = ""
    var code = -1
    try:
      let p = startProcess(unshareExe, args = args,
        options = {poStdErrToStdOut})
      output = p.outputStream.readAll().strip()
      code = p.waitForExit()
      p.close()
    except OSError as e:
      output = e.msg
    if code == 0:
      return ""
    "unprivileged user namespaces are not usable here (unshare " &
      args.join(" ") & " exited " & $code & ": " & output & ")." &
      restrictionNote()
  else:
    discard extraFlags
    "unprivileged user namespaces are a Linux facility"

proc hostTool*(name: string): string =
  ## A host tool, from PATH or its usual place. `newuidmap` and `sg` must be
  ## the set-user-id ones the distribution installs (on NixOS,
  ## `/run/wrappers/bin`, which is on PATH).
  ##
  ## The path is returned AS FOUND, never with its symlinks resolved. Shadow
  ## installs `sg` as a symlink to `newgrp` (Debian and Ubuntu, and so
  ## GitHub's hosted images: `/usr/bin/sg -> newgrp`), and the one binary
  ## acts as `sg` only when started by that name. Started as `newgrp`,
  ## `newgrp <group> -c <command>` ignores the command and starts a login
  ## shell that reads its commands from stdin: with a pipe nobody writes
  ## there, it waits for ever (the 600 s hang of
  ## `t_user_namespace_primary_group` on the hosted runner), and with
  ## `/dev/null` it exits 0 having run nothing. `findExe` follows symlinks
  ## unless told not to.
  result = findExe(name, followSymlinks = false)
  if result.len == 0 and fileExists("/usr/bin/" & name):
    result = "/usr/bin/" & name

proc primaryGroupId*(): int =
  ## The account's primary gid (`pw_gid` of the real uid): the gid a process
  ## started through `underPrimaryGroup` runs with, and so the gid a test
  ## maps to itself in such a namespace. The real gid when the account has
  ## no passwd entry (newuidmap then refuses it, naming why).
  when defined(linux):
    let entry = getpwuid(getuid())
    if entry == nil: int(getgid()) else: int(entry.pw_gid)
  else:
    -1

proc underPrimaryGroup*(command: openArray[string]):
    tuple[command: seq[string], refused: string] =
  ## `command` (an `unshare` that maps subordinate ids, with its arguments)
  ## as it must be started so that `newuidmap(1)` accepts it: unchanged when
  ## this process's real gid is already its account's primary group, and
  ## otherwise `sg <primary group> -c 'exec <command>'`. `exec` keeps the
  ## shell's process id for the `unshare` (and, without `--fork`, the
  ## program it runs). Whether that is the STARTED process depends on `sg`:
  ## one that execs the shell (NixOS) leaves it so, while shadow with
  ## `SYSLOG_SG_ENAB yes` in `/etc/login.defs` (Debian and Ubuntu, and so
  ## GitHub's hosted images) forks, stays as the set-user-id parent to log
  ## the group's end, and runs the shell as its child. A caller that signals
  ## the command or enters its namespace by pid takes the pid from
  ## `startedProcessId`, never from `Process.processID`. `sg` keeps the
  ## environment, except that the dynamic loader drops `LD_*` across its
  ## set-user-id exec.
  ##
  ## `refused` is non-empty, naming the prerequisite, only where the switch
  ## is impossible: no `sg(1)`, or a primary gid with no group name.
  result = (command: @command, refused: "")
  when defined(linux):
    let entry = getpwuid(getuid())
    if entry == nil or getgid() == entry.pw_gid:
      return
    let primary = getgrgid(entry.pw_gid)
    let sg = hostTool("sg")
    if primary == nil or sg.len == 0:
      result.refused = "PREREQUISITE MISSING: this process's real gid " &
        $getgid() & " is not its account's primary group " & $entry.pw_gid &
        ", which newuidmap(1) refuses, and " &
        (if sg.len == 0: "sg(1) is not installed to switch back"
          else: "that group has no name for sg(1)") &
        "; run the test from a process whose real gid is the primary group"
      return
    result.command = @[sg, $primary.gr_name, "-c",
      "exec " & quoteShellCommand(command)]

proc startedProcessId*(p: Process; budgetMillis = 10_000): int =
  ## The pid of the command `p` was started with through
  ## `underPrimaryGroup`: `p.processID` itself, or, where `sg` stays as the
  ## parent (see `underPrimaryGroup`), its child, which is the shell that
  ## `exec`s the command. Waits up to `budgetMillis` for `sg` to either
  ## replace itself or start that child; `p.processID` when it does neither
  ## in time, when `p` has exited, and off Linux.
  ##
  ## `p` is recognised as `sg` by its `/proc/<pid>/comm` (`sg`, or `newgrp`
  ## where it is started by that name), which the kernel sets from the
  ## executed file's name and lets any process read (mode 0644), even
  ## while `sg` runs set-user-id. The child is found through
  ## `/proc/<pid>/task/<pid>/children` (kernel `CONFIG_PROC_CHILDREN`), and
  ## otherwise by the parent pid each `/proc/<pid>/stat` names.
  ##
  ## Until `p` shows a comm other than the calling thread's own, it is still
  ## the copy `startProcess` forked, and is waited for: `startProcess` returns
  ## once its close-on-exec error pipe closes, and `begin_new_exec` in the
  ## kernel's `fs/exec.c` closes those descriptors BEFORE it sets the new
  ## comm. Read in that window, `sg` would pass for the command. A command
  ## that is a copy of this program therefore costs the whole budget.
  result = p.processID
  when defined(linux):
    proc readOr(path: string): string =
      try: readFile(path) except IOError, OSError: ""
    proc childOf(pid: int): int =
      for field in readOr("/proc/" & $pid & "/task/" & $pid &
                          "/children").splitWhitespace():
        try: return parseInt(field) except ValueError: discard
      for kind, entry in walkDir("/proc", relative = true):
        if kind != pcDir or entry.len == 0 or not entry[0].isDigit: continue
        let stat = readOr("/proc/" & entry & "/stat")
        # `pid (comm) state ppid ...`: comm may hold spaces and parentheses,
        # so the fields are counted from the last `)`.
        let close = stat.rfind(')')
        if close < 0: continue
        let fields = stat[close + 1 .. ^1].splitWhitespace()
        if fields.len > 1 and fields[1] == $pid:
          try: return parseInt(entry) except ValueError: discard
      0
    let pid = p.processID
    # The thread's, not the process's: the fork copies the calling thread.
    let own = readOr("/proc/thread-self/comm").strip()
    var waited = 0
    while true:
      if not p.running: return
      let comm = readOr("/proc/" & $pid & "/comm").strip()
      if comm != own or own.len == 0:
        if comm notin ["sg", "newgrp"]: return
        let child = childOf(pid)
        if child > 0: return child
      if waited >= budgetMillis: return
      sleep(10)
      waited += 10

proc runWithoutTerminal*(command: openArray[string]): int =
  ## Run `command` (an absolute path and its arguments) to completion with
  ## stdin on `/dev/null` and NO CONTROLLING TERMINAL, its stdout and stderr
  ## inherited, and return its exit status (128 + the signal when a signal
  ## ended it, -1 when it could not be started).
  ##
  ## This is the non-interactive form of `sg(1)`. `sg` asks for the group's
  ## password whenever shadow's membership check fails -- it reads members
  ## from `/etc/gshadow` where that exists, which an unprivileged test cannot
  ## read, so `/etc/group` cannot predict it. Shadow before 4.14 (Ubuntu
  ## 24.04 ships 4.13) asks with glibc's `getpass(3)`, which reads `/dev/tty`
  ## and, where the process has no controlling terminal, falls back to
  ## stdin; a child of `startProcess` holds a pipe there that nobody writes
  ## or closes. Later shadow (`readpassphrase(3)` with `RPP_REQUIRE_TTY`)
  ## waits wherever a terminal exists. With neither a terminal nor readable
  ## stdin the prompt reads end-of-file and `sg` fails at once, which the
  ## caller reports. See shadow's `src/newgrp.c` (`check_perms`) and
  ## https://man7.org/linux/man-pages/man3/getpass.3.html.
  ##
  ## The child gives up the terminal with `TIOCNOTTY` rather than `setsid(2)`
  ## so that it stays in this process group, which the test runner kills on
  ## its bound (https://man7.org/linux/man-pages/man2/TIOCNOTTY.2const.html:
  ## a process that is not a session leader just loses its terminal).
  when defined(linux):
    if command.len == 0:
      return -1
    # Everything the child needs is prepared before the fork: the child
    # only makes system calls and execs.
    let argv = allocCStringArray(command)
    defer: deallocCStringArray(argv)
    let path = command[0]
    let pid = fork()
    if pid < 0:
      return -1
    if pid == 0:
      let null = posix.open("/dev/null", O_RDWR)
      if null < 0 or dup2(null, 0) < 0:
        exitnow(126)
      if null != 0:
        discard posix.close(null)
      let tty = posix.open("/dev/tty", O_RDWR or O_NOCTTY)
      if tty >= 0:
        discard ioctl(tty, TIOCNOTTY)
        discard posix.close(tty)
      discard execv(path.cstring, argv)
      exitnow(127)
    var status: cint
    while waitpid(pid, status, 0) < 0:
      if errno != EINTR:
        return -1
    if WIFEXITED(status): int(WEXITSTATUS(status))
    elif WIFSIGNALED(status): 128 + int(WTERMSIG(status))
    else: -1
  else:
    discard command
    -1

proc supplementaryGroupsToSwitchTo*(): seq[string] =
  ## The named supplementary groups of this process other than the account's
  ## primary group: the groups a test may `sg` to in order to run with
  ## another real gid. Those that `/etc/group` lists the account in come
  ## first, since `sg` lets a listed member in without a password; the rest
  ## follow, because membership is finally decided by `/etc/gshadow`, which
  ## only `sg` itself can read.
  when defined(linux):
    let user = getpwuid(getuid())
    let primary = Gid(primaryGroupId())
    var groups: array[0 .. 255, Gid]
    let count = getgroups(cint(groups.len), addr groups)
    var listed, unlisted: seq[string]
    for i in 0 ..< max(count, 0):
      if groups[i] == primary: continue
      let entry = getgrgid(groups[i])
      if entry == nil: continue
      let name = $entry.gr_name
      if name in listed or name in unlisted: continue
      var member = false
      if user != nil and entry.gr_mem != nil:
        var k = 0
        while entry.gr_mem[k] != nil:
          if $entry.gr_mem[k] == $user.pw_name: member = true
          inc k
      if member: listed.add name else: unlisted.add name
    listed & unlisted
  else:
    @[]
