## WHICH LEASE MAY HAVE A WITNESS (`registerLeaseWitness`), AND WHAT STATUS
## SAYS OF ONE THAT THE LEASE FILE HAS NO ROOM FOR.
##
## Every case names this process's own cgroup, with this process as the child.
## The daemon object lives in this process too, so the daemon's own rule
## refuses that cgroup, with a reason: a lease that gets no reason was never
## asked about it, and one that gets another reason was refused earlier.
##
## NO MOCKS: the real procedures, on a daemon object that serves no socket.

when defined(linux):
  import std/[json, options, os, strutils, tables, unittest]
  from std/posix import getuid

  import runquota_core
  import runquota_protocol
  import runquota_ipc
  import runquota_daemon {.all.}
  import runquota_daemon/child_identity
  import runquota_daemon/host_administrator

  let own = uint64(getCurrentProcessId())

  proc testDaemon(): RunQuotaDaemon =
    initDaemon(DaemonConfig(
      daemonId: 1'u64,
      cpuSlots: milliCpu(4000),
      memoryBytes: bytes(1'u64 shl 32),
      ioSlots: 8'u32,
      machines: initTable[string, MachineCapacity](),
      cpuShareGroups: initTable[string, CpuShareGroup](),
      namedPoolCaps: initTable[string, uint32](),
      version: "test",
      pressureSource: pressureSourceUnavailable))

  proc ownLease(id: uint64): LeaseRow =
    LeaseRow(id: leaseId(id), label: "lease " & $id,
      state: leaseStateRunning, childProcessId: own,
      childStartStamp: processStartStamp(own),
      peer: PeerIdentity(kind: peerIdentityProcess, processId: own,
        userId: uint64(getuid())))

  proc foreignService(): tuple[path: string; process: uint64] =
    ## A cgroup of this host that belongs to root and holds a process of
    ## another user, with that process; an empty path when there is none.
    for path in walkDirs("/sys/fs/cgroup/system.slice/*.service"):
      try:
        let first = readFile(path / "cgroup.procs").splitLines()[0]
        if first.len == 0: continue
        let uid = readFile("/proc" / first / "status")
        for line in uid.splitLines():
          if line.startsWith("Uid:") and
              line.splitWhitespace()[1] != $getuid():
            return (path, uint64(parseUInt(first)))
      except CatchableError:
        discard

  suite "which lease may have a witness":
    test "a host lease's cgroup is judged; a sub-lease's and a foreign one's not":
      let path = cgroupOf(readFile("/proc/self/cgroup"))
      if not path.isWitnessPath:
        echo "SKIPPED: this test runs in the root cgroup"
        skip()
      else:
        var daemon = testDaemon()
        var host = ownLease(1)
        daemon.registerLeaseWitness(host, path)
        check host.witness.path == ""
        check "client that registered it" in host.witnessProblem

        var sub = ownLease(2)
        sub.parentLeaseId = 1
        daemon.registerLeaseWitness(sub, path)
        check sub.witness.path == ""
        check sub.witnessProblem == ""

        var foreign = ownLease(3)
        foreign.foreignPidNamespace = true
        daemon.registerLeaseWitness(foreign, path)
        check foreign.witness.path == ""
        check foreign.witnessProblem == ""

        var silent = ownLease(4)
        daemon.registerLeaseWitness(silent, "")
        check silent.witnessProblem == ""

        var unnamed = ownLease(5)
        unnamed.peer = PeerIdentity(kind: peerIdentityUnavailable)
        daemon.registerLeaseWitness(unnamed, path)
        check "does not name the client" in unnamed.witnessProblem

    test "a process and a cgroup of another user are never a witness":
      # The lease's tree runs as its client's user, so neither is part of it.
      let (path, process) = foreignService()
      if path.len == 0:
        echo "SKIPPED: this host has no service of another user in a cgroup"
        skip()
      else:
        var daemon = testDaemon()
        var claimed = ownLease(1)
        claimed.childProcessId = process
        claimed.childStartStamp = processStartStamp(process)
        daemon.registerLeaseWitness(claimed, path)
        checkpoint path & ": " & claimed.witnessProblem
        # THE CLAUSE.
        check claimed.witness.path == ""
        check "runs as another user" in claimed.witnessProblem

    test "only an administrator ends a lost lease":
      # Not its owner either: this is a decision about the host's budget.
      let gone = own + 1'u64 shl 40
      for (state, child, stamp, user, outcome) in [
          (leaseStateSupervisorLost, gone, 1'u64, uint64(getuid()),
            lostLeaseReleased),
          (leaseStateSupervisorLost, gone, 1'u64, 0'u64, lostLeaseReleased),
          (leaseStateSupervisorLost, gone, 1'u64, uint64(getuid()) + 1,
            lostLeaseNotPermitted),
          (leaseStateRunning, gone, 1'u64, uint64(getuid()),
            lostLeaseStillHeld),
          (leaseStateSupervisorLost, own, processStartStamp(own),
            uint64(getuid()), lostLeaseChildRuns),
          # Never stamped: the pid may be anybody's by now, or its own.
          (leaseStateSupervisorLost, own, 0'u64, uint64(getuid()),
            lostLeaseNeedsForce)]:
        checkpoint $outcome & " for " & $user & " in " & $state
        var daemon = testDaemon()
        var lease = ownLease(1)
        lease.state = state
        lease.childProcessId = child
        lease.childStartStamp = stamp
        lease.peer.userId = uint64(getuid()) + 1
        daemon.leases[1] = lease
        let asker = PeerIdentity(kind: peerIdentityProcess, processId: own,
          userId: user)
        check daemon.releaseLostLease(asker, 1, force = false).outcome ==
          outcome
        check daemon.leases.hasKey(1) == (outcome != lostLeaseReleased)
        if outcome == lostLeaseReleased:
          check daemon.releaseLostLease(asker, 1, force = false).outcome ==
            lostLeaseUnknown
        elif outcome == lostLeaseNotPermitted:
          # And nothing about the lease, not even that it is there.
          check daemon.releaseLostLease(asker, 1, force = false) ==
            daemon.releaseLostLease(asker, 99, force = false)
        # `force` opens the one refusal that says so, and no other.
        if outcome notin {lostLeaseReleased, lostLeaseUnknown}:
          let forced = daemon.releaseLostLease(asker, 1, force = true).outcome
          check forced == (if outcome == lostLeaseNeedsForce: lostLeaseReleased
            else: outcome)

    test "another user's lease neither loses nor blocks a witness":
      let path = cgroupOf(readFile("/proc/self/cgroup"))
      if not path.isWitnessPath:
        echo "SKIPPED: this test runs in the root cgroup"
        skip()
      else:
        # `theirs` is another user's: above, at and below the one asked for.
        for (theirs, shared) in [(path.parentDir, false), (path, true),
            (path & "/inner", true)]:
          checkpoint theirs
          var daemon = testDaemon()
          var first = ownLease(1)
          first.peer.userId = uint64(getuid()) + 1
          first.witness = LeaseWitness(path: theirs, inode: 1)
          daemon.leases[1] = first
          var second = ownLease(2)
          daemon.registerLeaseWitness(second, path)
          check ("shared with another lease" in second.witnessProblem) == shared
          check daemon.leases[1].witness == first.witness

    test "another live lease's cgroup is taken, an ended lease's is not":
      let path = cgroupOf(readFile("/proc/self/cgroup"))
      if not path.isWitnessPath:
        echo "SKIPPED: this test runs in the root cgroup"
        skip()
      else:
        for state in [leaseStateRunning, leaseStateSupervisorLost,
            leaseStateFinished]:
          checkpoint $state
          var daemon = testDaemon()
          var first = ownLease(1)
          first.state = state
          first.witness = LeaseWitness(path: path & "/inner", inode: 1)
          daemon.leases[1] = first
          var second = ownLease(2)
          daemon.registerLeaseWitness(second, path)
          check ("shared with another lease" in second.witnessProblem) ==
            (state != leaseStateFinished)

    test "status names a lease whose record has no room for its witness":
      var daemon = testDaemon()
      var lease = ownLease(1)
      lease.witness = LeaseWitness(path: "/sys/fs/cgroup/short", inode: 1)
      daemon.leases[1] = lease
      let everything = Viewer(administrator: true)
      check parseJson(daemon.leaseFileEntriesJson(everything)){
        "affected"}.getInt(-1) == 0
      lease.witness.path = "/sys/fs/cgroup/" & repeat('x', 2000)
      daemon.leases[1] = lease
      let missing = parseJson(daemon.leaseFileEntriesJson(everything))
      check missing{"affected"}.getInt() == 1
      check $missing{"leases"}[0]{"kinds_left_out"} == "[1]"
      # The lease's owner sees it named; another user sees the count only.
      let owner = ownerIdOf(lease.peer)
      check owner.isSome
      let mine = parseJson(daemon.leaseFileEntriesJson(Viewer(owner: owner)))
      check mine{"leases"}.len == 1
      let other = parseJson(daemon.leaseFileEntriesJson(
        Viewer(owner: some(owner.get + 1))))
      check other{"affected"}.getInt() == 1
      check other{"leases"}.len == 0
else:
  import ../../../tests/support/reasoned_skip
  platformUnavailable("t_lease_witness_registration", "Linux",
    "a lease's witness is a cgroup v2 directory")
