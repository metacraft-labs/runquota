## A LEASE FILE WHOSE SUB-LEASE TREE IS BROKEN IS CHARGED TO THE HOST
## (the user book's "Running leases across a restart").
##
## A record names its parent by lease id in the same file. A file in which a
## record is its own parent, two records are each other's parent, or a
## parent is missing cannot say what those records belonged to. Loaded as
## sub-leases they charge nothing, and the next daemon grants their capacity
## a second time on top of the processes still running. They are reloaded
## as host leases charged at their recorded charge instead, and so is
## anything below them: charging too much errs the way a duplicate lease id
## already does.
##
## THE SCENE. A lease file built by hand with the persistence module, beside
## the endpoint, before the daemon starts: a self-parented record (2000m),
## a two-record cycle (1000m each), a record whose parent is missing (1000m),
## and a well-formed root (1000m) with one sub-lease (500m). Every record
## names a live child (a `sleep` this test owns, with its real start stamp),
## so the orphan policy keeps them all. The daemon must charge the host
## 2000 + 1000 + 1000 + 1000 + 1000 = 6000m and show only the well-formed
## sub-lease as one.
##
## Before the fix the self-parent and the cycle loaded as sub-leases
## charging nothing and the missing-parent record was dropped: the host was
## charged 1000m.
##
## NO MOCKS: the real lease-file writer, the built daemon, a real child.

when defined(posix):
  import std/[json, os, osproc, posix, strutils, unittest]

  from shm_lease/anchor import processStartTime
  import runquota_core/types
  import runquota_persistence/crash_recovery
  import daemon_restart_fixture

  proc record(id, parent: uint64; cpu: uint32; child: int): LeaseRecord =
    LeaseRecord(leaseId: id, sessionId: 1, childPid: uint64(child),
      childStartStamp: processStartTime(child), cpuMilli: cpu,
      memoryBytes: 1'u64 shl 20, ownerId: uint64(getuid()), ownerKind: 2,
      ioClass: ioNormal, purpose: leasePurposeWork,
      priority: priorityNormal, processCount: 1, machineId: "local",
      label: "lease-" & $id, originRunId: 0x5151'u64, originLeaseId: id,
      parentLeaseId: parent)

  suite "a lease file with a broken sub-lease tree":
    test "self-parent, cycle and missing parent are charged to the host":
      var scene = newScene("rqlfb")
      defer: scene.cleanup()
      let child = startProcess("sleep", args = ["120"],
        options = {poUsePath})
      defer: killAndClose(child)
      let pid = child.processID
      createDir(scene.endpointDir)
      setFilePermissions(scene.endpointDir,
        {fpUserRead, fpUserWrite, fpUserExec})
      var file = createLeaseFile(scene.leaseFilePath, 0x5151'u64, [
        record(1, 1, 2000, pid),   # its own parent
        record(2, 3, 1000, pid),   # a cycle ...
        record(3, 2, 1000, pid),   # ... of two
        record(4, 99, 1000, pid),  # a parent not in the file
        record(5, 0, 1000, pid),   # a well-formed root
        record(6, 5, 500, pid)],   # and its sub-lease
        slotCount = 16)
      prerequisite file.state == lfsOpen,
        "the hand-built lease file was not written: " & file.reason
      file.close()

      scene.startDaemon()
      let leases = scene.leasesJson()
      checkpoint "leases: " & $leases
      var hostLeases = 0
      var subLeases: seq[string] = @[]
      var rootId = -1'i64
      var subParent = -2'i64
      for lease in leases{"leases"}.getElems():
        check lease{"recharged"}.getBool()
        let label = lease{"label"}.getStr()
        if lease{"parent_lease_id"}.getBiggestInt() == 0:
          inc hostLeases
        else:
          subLeases.add(label)
        if label == "lease-5": rootId = lease{"id"}.getBiggestInt()
        if label == "lease-6":
          subParent = lease{"parent_lease_id"}.getBiggestInt()
      # Every broken record is a host lease; the one well-formed sub-lease
      # stays under its root.
      check hostLeases == 5
      check subLeases == @["lease-6"]
      check subParent == rootId
      let status =
        try: parseJson(scene.statusText())
        except CatchableError: newJObject()
      checkpoint "status: " & $status
      check status{"reserved"}{"cpu_milli"}.getBiggestInt() == 6000
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_lease_file_broken_tree_is_charged_to_the_host", "POSIX",
    "the scene writes a POSIX lease file and owns a POSIX child")
