## The session group of a client that was given none: its systemd service.
##
## A service unit starts with an environment of its own, so the
## `RUNQUOTA_SESSION` of whoever started it (`systemd-run`, a timer, a
## manager) does not reach the RunQuota clients in it. All of them then
## shared their user's `interactive` group with every other such client. The
## unit's name says which body of work they belong to, so it is their group.
##
## ONLY A `.service` COUNTS. A scope keeps the environment of the process that
## started it, so nothing was lost there; a login session or a terminal is a
## scope as well, and `interactive` is its group.

import std/strutils

when defined(linux):
  import std/syncio

const MaxUnitGroupBytes* = 128
  ## The longest session group name (`MaxSessionGroupBytes`); a unit's name
  ## can be longer and is then cut.

proc holdsManyWorks(component: string): bool =
  ## A service that is no body of work itself: `user@<uid>.service`, the
  ## user's service manager, which holds all of the user's own units; and an
  ## ssh server, which holds every login where no login session is set up.
  ##
  ## A desktop can run its terminals inside a service too, and that one
  ## cannot be told by its name: they then share its group (stated in the
  ## guide).
  for prefix in ["user@", "sshd@", "sshd-", "ssh@"]:
    if component.startsWith(prefix):
      return true
  component in ["sshd.service", "ssh.service"]

proc unitGroupFromCgroup*(procSelfCgroup: string): string =
  ## The innermost service in a process's cgroup v2 path, from the text of its
  ## `/proc/<pid>/cgroup`, or "" when it runs in none.
  for line in procSelfCgroup.splitLines():
    if not line.startsWith("0::"):
      continue
    for component in line[3 .. ^1].split('/'):
      if component.endsWith(".service") and component != ".service" and
          not component.holdsManyWorks:
        result = component
  if result.len > MaxUnitGroupBytes:
    result.setLen(MaxUnitGroupBytes)

proc unitSessionGroup*(): string =
  ## This process's service, or "" when it runs in none, or where there are no
  ## systemd units.
  when defined(linux):
    try: unitGroupFromCgroup(readFile("/proc/self/cgroup"))
    except IOError, OSError: ""
  else:
    ""
