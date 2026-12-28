## Which session group a client in a systemd service is given.
##
## The parser is pure; its inputs are `/proc/<pid>/cgroup` texts as the kernel
## writes them. `tests/integration/t_run_lane` starts a real service.
##
## Mutations: taking the outermost service makes every unit of a user one
## group (case 1); counting `user@<uid>.service` gives a terminal that group
## (case 2).

import std/[strutils, unittest]

import runquota_core
import runquota_core/unit_group

const UserManager = "0::/user.slice/user-1000.slice/user@1000.service/"

const NoService = [
  "",
  "0::/\n",
  UserManager & "init.scope\n",
  UserManager & "app.slice/app-term-12.scope\n",
  "0::/user.slice/user-1000.slice/session-3.scope\n",
  "0::/system.slice/sshd.service\n",
  "0::/system.slice/sshd-vsock@1-22.service\n",
  "0::/system.slice/system-sshd.slice/sshd@4-22.service\n",
  UserManager & "runquota.slice/group-a/run-7\n",
  "4:memory:/x.service\n"]
  ## Places that are no service of their own. An ssh server without login
  ## sessions holds every login, so it is among them.

suite "the session group of a systemd service":
  test "a service is its own group, the innermost one":
    check unitGroupFromCgroup(UserManager & "app.slice/build-a.service\n") ==
      "build-a.service"
    check unitGroupFromCgroup("0::/system.slice/ci@3.service\n") ==
      "ci@3.service"
    check unitGroupFromCgroup(
      "0::/system.slice/outer.service/inner.service/leaf\n") == "inner.service"
    # A hybrid host lists its v1 hierarchies first.
    check unitGroupFromCgroup("4:memory:/x.service\n" &
      "0::/system.slice/y.service\n") == "y.service"

  test "a terminal, a login, a scope and a container have none":
    for text in NoService:
      checkpoint(text)
      check unitGroupFromCgroup(text) == ""

  test "a long unit name is cut to a valid group name":
    check MaxUnitGroupBytes == MaxSessionGroupBytes
    let name = unitGroupFromCgroup("0::/" & repeat('a', 240) & ".service\n")
    check name.len == MaxSessionGroupBytes
    check sessionGroupNameProblem(name) == ""
