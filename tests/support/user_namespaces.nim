## WHETHER THIS HOST LETS AN UNPRIVILEGED USER CREATE A USABLE USER NAMESPACE,
## and, when it does not, a failure message that names the prerequisite and
## the remedy.
##
## Several Linux integration tests need a second kernel identity or a private
## mount: `t_class_sockets` (real accounts in a namespace with subordinate
## ids), `t_session_group_admission` (a connection from another uid),
## `t_foreign_namespace_client` (a client in its own user and pid namespace)
## and `t_stats_table_on_a_full_filesystem` (a private tmpfs). They create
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

import std/[os, osproc, streams, strutils]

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
