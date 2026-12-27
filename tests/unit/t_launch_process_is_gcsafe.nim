## `launchProcess` stays callable from GC-safe code.
##
## WHY. Consumers call the launcher from `{.gcsafe.}` code -- a thread
## procedure, or a callback typed `gcsafe` -- and Nim refuses to compile
## such a caller as soon as anything `launchProcess` reaches is not GC-safe.
## An indirect call through a procedure type that is not declared `gcsafe`
## is enough: the group-priority reader the launch calls to pick a cgroup
## weight was once such a type, and a downstream build broke on it while
## this repository's own suite, which never calls the launcher from GC-safe
## code, stayed green. This file is that caller.
##
## FALSIFYING MUTATION: dropping `gcsafe` from
## `cgroup_placement.GroupPriorityRead` makes this file fail to compile
## ("'launchFromGcSafeCode' is not GC-safe as it calls 'launchProcess'").
##
## The same holds for ending a launched tree: `killNow`, `killOwnLeafOf` and
## `settleOwnLeaf` reach, on Linux, the own leaf's kill (`own_leaf`), whose
## freeze fallback is declared ahead of its use. A forward declaration
## carries only the effects written on it, so one without `gcsafe` made
## every caller of the leaf kill not GC-safe.
##
## FALSIFYING MUTATION: dropping the effects from
## `own_leaf.killFrozenProcsRaw` (its forward declaration and its
## definition) makes this file fail to compile
## ("'killLeafFromGcSafeCode' is not GC-safe as it calls 'killOwnLeaf'").
##
## No mocks: nothing is launched; compiling the callers is the test.

import std/unittest

import runquota_process
import runquota_process/cgroup_placement
import runquota_core

proc launchFromGcSafeCode(spec: CommandSpec): LaunchedProcess {.gcsafe.} =
  launchProcess(spec)

proc readPriorityFromGcSafeCode(source: GroupPrioritySource;
                                priority: var SessionPriority): bool {.
    gcsafe.} =
  source.readNow(priority)

proc killNowFromGcSafeCode(child: var LaunchedProcess) {.gcsafe.} =
  child.killNow()

proc killOwnLeafOfFromGcSafeCode(child: LaunchedProcess): bool {.gcsafe.} =
  child.killOwnLeafOf()

proc settleOwnLeafFromGcSafeCode(child: var LaunchedProcess): LeafSettle {.
    gcsafe.} =
  child.settleOwnLeaf()

when defined(linux):
  proc killLeafFromGcSafeCode(fd: cint; inode: uint64;
                              problem: var string): bool {.gcsafe.} =
    killOwnLeaf(fd, inode, problem)

  proc killLeafRawFromGcSafeCode(fd: cint; inode: uint64): bool {.gcsafe.} =
    killOwnLeafRaw(fd, inode)

suite "launch_process_is_gcsafe":
  test "the launcher and the priority read are callable from GC-safe code":
    # Taking the procedures' addresses keeps them from being dropped as
    # unused; the property itself was checked when this file compiled.
    let launcher: proc (spec: CommandSpec): LaunchedProcess {.gcsafe.} =
      launchFromGcSafeCode
    let reader: proc (source: GroupPrioritySource;
                      priority: var SessionPriority): bool {.gcsafe.} =
      readPriorityFromGcSafeCode
    check not launcher.isNil
    check not reader.isNil
    var priority: SessionPriority
    check not readPriorityFromGcSafeCode(GroupPrioritySource(), priority)

  test "ending a launched tree and its own leaf is callable from GC-safe code":
    let killer: proc (child: var LaunchedProcess) {.gcsafe.} =
      killNowFromGcSafeCode
    let leafKiller: proc (child: LaunchedProcess): bool {.gcsafe.} =
      killOwnLeafOfFromGcSafeCode
    let settler: proc (child: var LaunchedProcess): LeafSettle {.gcsafe.} =
      settleOwnLeafFromGcSafeCode
    check not killer.isNil
    check not leafKiller.isNil
    check not settler.isNil
    when defined(linux):
      let fdKiller: proc (fd: cint; inode: uint64;
                          problem: var string): bool {.gcsafe.} =
        killLeafFromGcSafeCode
      let rawKiller: proc (fd: cint; inode: uint64): bool {.gcsafe.} =
        killLeafRawFromGcSafeCode
      check not fdKiller.isNil
      check not rawKiller.isNil
