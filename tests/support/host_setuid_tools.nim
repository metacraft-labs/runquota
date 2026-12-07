## THE SET-USER-ID ID-MAPPING HELPERS ARE THE HOST'S, AND ARE FOUND THERE.
##
## A test that maps a range of subordinate ids into a user namespace
## (`unshare --map-users=...`, `--map-groups=...`) needs `newuidmap` and
## `newgidmap`, and only the copies the HOST installs work: they write
## another process's `uid_map` / `gid_map`, which needs the set-user-id bit
## (or a file capability) that only the distribution can grant. A copy in the
## Nix store has neither -- the store holds no set-user-id file -- so no tool
## provisioning can supply one. Where the host puts them differs: NixOS keeps
## the wrapper in `/run/wrappers/bin`, other distributions in `/usr/bin`.
##
## A `PATH` lookup alone misses them whenever `PATH` is not the login one:
## under `repro test` an action's `PATH` holds the tools the recipe declares,
## and neither directory is on it. The test then reported the helper missing
## on a host that has it.
##
## `findSetuidTool` looks on `PATH` (absolute elements only), then in
## `SetuidToolDirs`, and answers "" when the host has none, so the caller
## names the missing prerequisite in its own words. `addToolDirsToPath` puts
## the directories of the tools it found at the front of a child's `PATH`:
## `unshare` runs `newuidmap` and `newgidmap` by their bare names, so finding
## them here is not enough -- the `unshare` process must find them too.
##
## This file's name does not begin with `t`: the runners take every
## `t*.nim` under `tests/` for a test.

import std/[os, strtabs, strutils]

const
  SetuidToolDirs* = ["/run/wrappers/bin", "/usr/bin"]
    ## Where a host installs its set-user-id helpers, in the order tried
    ## after `PATH`: NixOS's security wrappers, then the usual place.

proc isRunnableFile(path: string): bool =
  ## A regular file (or a link to one) with an execute bit.
  if not fileExists(path): return false
  getFilePermissions(path) * {fpUserExec, fpGroupExec, fpOthersExec} != {}

proc resolveSetuidTool*(name, searchPath: string;
                        conventional: openArray[string]): string =
  ## `name` from `searchPath` (a `PATH` value), then from each directory in
  ## `conventional`. Absolute, or "" when it is in none of them.
  for directory in searchPath.split(PathSep):
    # An empty or relative element is resolved from the current directory
    # by `execvp`; a test must not pick up a helper from wherever it runs.
    if not directory.isAbsolute: continue
    let candidate = directory / name
    if isRunnableFile(candidate):
      return candidate
  for directory in conventional:
    let candidate = directory / name
    if isRunnableFile(candidate):
      return candidate
  ""

proc findSetuidTool*(name: string): string =
  ## The host's `name` (`newuidmap`, `newgidmap`), by absolute path, or "".
  resolveSetuidTool(name, getEnv("PATH"), SetuidToolDirs)

proc addToolDirsToPath*(env: StringTableRef; tools: openArray[string]) =
  ## Put the directory of each path in `tools` at the front of `env`'s
  ## `PATH`, once each and in order, so a child that runs them by bare name
  ## (`unshare`) finds the same ones. Empty entries are ignored.
  var front: seq[string] = @[]
  for tool in tools:
    if tool.len == 0: continue
    let directory = tool.parentDir
    if directory notin front: front.add(directory)
  if front.len == 0: return
  var rest: seq[string] = @[]
  for element in env.getOrDefault("PATH").split(PathSep):
    if element.len > 0 and element notin front: rest.add(element)
  env["PATH"] = (front & rest).join($PathSep)
