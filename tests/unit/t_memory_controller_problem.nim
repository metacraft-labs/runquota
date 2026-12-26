## `memoryControllerProblem` for a root inside the caller's limited cgroup
## (`CgroupRoot.holder`): the holder's own `cgroup.controllers` decides. A
## file that lists `memory` is no problem; one that does not list it says the
## controller is missing; one that cannot be read says so, and does not claim
## the controller is missing. Plain directories stand in for the cgroups: only
## the file is read.

import std/[os, strutils, unittest]

when defined(linux):
  import runquota_process/cgroup_placement
  import runquota_cli_support/run_command {.all.}

  suite "the memory controller in the holder's cgroup":
    let root = getTempDir() / ("rq-memctl-" & $getCurrentProcessId())
    removeDir(root)
    createDir(root)

    proc holderWith(name, controllers: string; write = true): CgroupRoot =
      let dir = root / name
      createDir(dir)
      if write:
        writeFile(dir / "cgroup.controllers", controllers)
      CgroupRoot(state: crsExplicit, path: dir / "runquota", holder: dir)

    test "CONTROL: memory listed: no problem":
      check memoryControllerProblem(holderWith("listed", "cpu io memory\n")) ==
        ""

    test "memory not listed: the controller is missing":
      let problem = memoryControllerProblem(holderWith("unlisted", "cpu io\n"))
      checkpoint problem
      check "missing from its cgroup.controllers" in problem
      check "could not be read" notin problem

    test "the file cannot be read: it says so, and not that memory is " &
        "missing":
      let problem = memoryControllerProblem(holderWith("unreadable", "",
        write = false))
      checkpoint problem
      check "its cgroup.controllers could not be read" in problem
      check "missing" notin problem

    removeDir(root)
else:
  import ../support/reasoned_skip
  platformUnavailable("t_memory_controller_problem", "Linux",
    "memoryControllerProblem judges a cgroup v2 holder, and returns nothing " &
    "elsewhere")
