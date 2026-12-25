## WHICH CGROUP MAY BE A LEASE'S WITNESS, AND WHAT IT SAYS
## (`child_identity`).
##
## A child that is gone may have left processes behind. A lost lease is held
## while the cgroup its client registered holds any, so a cgroup that holds
## anything else than the lease's own tree could hold the lease for ever.
## Each refusal below is one such cgroup.
##
## NO MOCKS: the rules' inputs are paths and `/proc/<pid>/cgroup` text; the
## reading cases use a real directory with a `cgroup.events` file of the
## kernel's format, and this process's own `/proc` entry. Real cgroups are in
## `t_a_lost_lease_waits_for_what_its_child_left`.

when defined(linux):
  import std/[os, osproc, strutils, unittest]

  import runquota_daemon/child_identity

  const
    Root = "/sys/fs/cgroup/r"
    Leaf = Root & "/group-1/cap-42-7"

  proc refusal(path = Leaf; child = Leaf; client = Root & "/client";
               daemon = "/sys/fs/cgroup/daemon";
               others: seq[string] = @[]): string =
    witnessRefusal(path, child, client, daemon, others)

  proc inodeOf(dir: string): uint64 = uint64(getFileInfo(dir).id.file)

  template withDirectory(dir: untyped; body: untyped) =
    let dir = getTempDir() / ("rq-witness-" & $getCurrentProcessId())
    createDir(dir)
    try: body
    finally: removeDir(dir)

  suite "the witness of a lost lease":
    test "the leaf that holds the child and nobody else is accepted":
      check refusal() == ""
      check refusal(child = Leaf & "/sub/deep") == ""
      check refusal(others = @[Root & "/group-1/cap-42-8",
        Root & "/group-1/cap-42-70"]) == ""

    test "a path the kernel would not write is refused":
      for path in ["", "/", "/sys/fs/cgroup", "/sys/fs/cgroup/",
          "/sys/fs/cgroupx/a", "/tmp/a", "sys/fs/cgroup/a",
          "/sys/fs/cgroup/r/../r/cap-42-7", "/sys/fs/cgroup/..",
          "/sys/fs/cgroup/./a", "/sys/fs/cgroup//a", "/sys/fs/cgroup/a/",
          "/sys/fs/cgroup/a\nb", "/sys/fs/cgroup/a\0b"]:
        checkpoint escape(path)
        check not path.isWitnessPath
        check "not a directory below" in refusal(path = path, child = path)
      check "/sys/fs/cgroup/a".isWitnessPath
      check "/sys/fs/cgroup/a/..b/c.d".isWitnessPath

    test "a cgroup without the child is refused":
      for child in ["", Root & "/group-1", Root & "/group-1/cap-42-70",
          Root & "/group-1/cap-42-8"]:
        checkpoint child
        check "child is not in it" in refusal(child = child)

    test "a cgroup with the registering client is refused":
      for client in ["", Leaf, Leaf & "/sub"]:
        checkpoint client
        check "client that registered it" in refusal(client = client)

    test "a cgroup with the daemon is refused":
      for daemon in ["", Leaf, Leaf & "/sub"]:
        checkpoint daemon
        check "the daemon is in it" in refusal(daemon = daemon)

    test "a cgroup that another lease's tree shares is refused":
      for other in [Leaf, Leaf & "/sub", Root & "/group-1"]:
        checkpoint other
        check "shared with another lease" in
          refusal(others = @[Root & "/x", other])

    test "the cgroup is read from the unified line only":
      check cgroupOf("0::/a/b\n") == "/sys/fs/cgroup/a/b"
      check cgroupOf("3:cpu:/x\n0::/a\n") == "/sys/fs/cgroup/a"
      check cgroupOf("0::/\n") == "/sys/fs/cgroup"
      for text in ["", "\n", "3:cpu:/x\n", "10::/a\n", "0:x:/a\n"]:
        checkpoint escape(text)
        check cgroupOf(text) == ""

    test "a child that has ended gives neither a witness nor a refusal":
      var problem = "unset"
      let own = uint64(getCurrentProcessId())
      let witness = registerWitness(Leaf, own, processStartStamp(own) + 1,
        own, [], problem)
      check witness.path == ""
      check problem == ""

    test "a client that has ended is in no cgroup":
      # This process is the child; the client is one that has exited. So the
      # next rule decides, which is the daemon's: it is this process too.
      let gone = startProcess("true", options = {poUsePath})
      let client = uint64(gone.processID)
      discard gone.waitForExit()
      gone.close()
      let own = uint64(getCurrentProcessId())
      let path = cgroupOf(readFile("/proc/self/cgroup"))
      if not path.isWitnessPath:
        echo "SKIPPED: this test runs in the root cgroup"
        skip()
      else:
        var problem = ""
        discard registerWitness(path, own, processStartStamp(own), client, [],
          problem)
        check "the daemon is in it" in problem

    test "only processes in the directory it is bound to count":
      check LeaseWitness().read == wrEmpty
      withDirectory(dir):
        let witness = LeaseWitness(path: dir, inode: inodeOf(dir))
        writeFile(dir / "cgroup.events", "populated 1\nfrozen 0\n")
        check witness.read == wrPopulated
        check LeaseWitness(path: dir, inode: witness.inode + 1).read == wrEmpty
        writeFile(dir / "cgroup.events", "populated 0\nfrozen 1\n")
        check witness.read == wrEmpty
      check LeaseWitness(path: getTempDir() / "rq-witness-none",
        inode: 1).read == wrEmpty

    test "one that is there and cannot be read is unreadable, not empty":
      withDirectory(dir):
        let witness = LeaseWitness(path: dir, inode: inodeOf(dir))
        check witness.read == wrUnreadable
        for text in ["", "populated\n", "populated 2\n", "frozen 0\n"]:
          writeFile(dir / "cgroup.events", text)
          checkpoint escape(text)
          check witness.read == wrUnreadable

    test "a witness only ever holds a lease whose child is gone":
      let own = uint64(getCurrentProcessId())
      let stamp = processStartStamp(own)
      withDirectory(dir):
        let witness = LeaseWitness(path: dir, inode: inodeOf(dir))
        check lostChildVerdict(own, stamp, witness) == cvAlive
        check lostChildVerdict(own, stamp + 1, witness) == cvWitnessUnreadable
        writeFile(dir / "cgroup.events", "populated 1\n")
        check lostChildVerdict(own, stamp + 1, witness) == cvWitnessPopulated
        # Never reported a child: nothing was started.
        check lostChildVerdict(0, 0, witness) == cvNoChild
        writeFile(dir / "cgroup.events", "populated 0\n")
        check lostChildVerdict(own, stamp, witness) == cvAlive
        check lostChildVerdict(own, stamp + 1, witness) == cvPidReused
      check lostChildVerdict(own, stamp + 1, LeaseWitness()) == cvPidReused
      check not cvWitnessPopulated.childGone
      check not cvWitnessUnreadable.childGone

    test "the lease-file entry gives back the witness, or none":
      let witness = LeaseWitness(path: Leaf, inode: 0x0102030405060708'u64)
      var back: LeaseWitness
      check decodeWitness(witness.encodeWitness, back)
      check back == witness
      for bytes in ["", "1234567", "12345678", "12345678/tmp/x",
          "12345678" & Leaf & "/", witness.encodeWitness[1 .. ^1]]:
        checkpoint escape(bytes)
        var none: LeaseWitness
        check not decodeWitness(bytes, none)
        check none == LeaseWitness()
else:
  import ../../../tests/support/reasoned_skip
  platformUnavailable("t_lease_witness", "Linux",
    "a lease's witness is a cgroup v2 directory")
