## `macosEnvironmentListHas` against real processes: a child started with a
## known environment, read back through `sysctl KERN_PROCARGS2`. No mocks:
## the point is the kernel's layout of the argument area.
##
## Linux has no such reader here (the leftover search that uses it is
## macOS's), so there the procedure must answer false, which is checked.

import std/[os, osproc, strtabs, unittest]

import runquota_host_macos

proc childWith(name, value: string): Process =
  ## `sleep 30` with `name=value` added to this process's environment.
  var env = newStringTable(modeCaseSensitive)
  for key, existing in envPairs():
    env[key] = existing
  env[name] = value
  startProcess("sleep", args = ["30"], env = env, options = {poUsePath})

suite "macosEnvironmentListHas":
  test "an item of a ':'-separated variable is found whole, nothing else":
    var child = childWith("RQ_TEST_TREE", "/a/fifo:/b%3Ac/fifo:/d/fifo")
    defer:
      child.terminate()
      discard child.waitForExit()
      child.close()
    sleep(200)
    var member: MacosTreeMember
    when defined(macosx):
      check readMacosTreeMember(int32(child.processID), member)
      check macosEnvironmentListHas(member, "RQ_TEST_TREE", "/a/fifo")
      check macosEnvironmentListHas(member, "RQ_TEST_TREE", "/b%3Ac/fifo")
      check macosEnvironmentListHas(member, "RQ_TEST_TREE", "/d/fifo")
      check not macosEnvironmentListHas(member, "RQ_TEST_TREE", "/b")
      check not macosEnvironmentListHas(member, "RQ_TEST_TREE", "/a")
      check not macosEnvironmentListHas(member, "RQ_TEST_TRE", "/a/fifo")
      check not macosEnvironmentListHas(member, "RQ_TEST_TREE", "")
    else:
      member = MacosTreeMember(pid: int32(child.processID))
      check not macosEnvironmentListHas(member, "RQ_TEST_TREE", "/a/fifo")

  test "a process that is gone, or a pid now naming another, answers false":
    var child = childWith("RQ_TEST_TREE", "/a/fifo")
    var member: MacosTreeMember
    when defined(macosx):
      check readMacosTreeMember(int32(child.processID), member)
    child.kill()
    discard child.waitForExit()
    child.close()
    check not macosEnvironmentListHas(member, "RQ_TEST_TREE", "/a/fifo")
    # The right pid with another start time: not the process that was found.
    when defined(macosx):
      var stale = member
      stale.startMicroseconds = stale.startMicroseconds + 1
      var live = childWith("RQ_TEST_TREE", "/a/fifo")
      defer:
        live.kill()
        discard live.waitForExit()
        live.close()
      sleep(200)
      stale.pid = int32(live.processID)
      check not macosEnvironmentListHas(stale, "RQ_TEST_TREE", "/a/fifo")
