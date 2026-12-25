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
  from std/posix import Stat, chmod, getuid, stat

  import runquota_daemon/child_identity

  const
    Root = "/sys/fs/cgroup/r"
    Leaf = Root & "/group-1/cap-42-7"

  proc refusal(path = Leaf; child = Leaf; client = Root & "/client";
               daemon = "/sys/fs/cgroup/daemon"; directory = "";
               others: seq[OtherWitness] = @[]): string =
    witnessRefusal(path, child, client, daemon, directory, others)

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
      for sameOwner in [true, false]:
        check refusal(others = @[
          OtherWitness(path: Root & "/group-1/cap-42-8", sameOwner: sameOwner),
          OtherWitness(path: Root & "/group-1/cap-42-70",
            sameOwner: sameOwner)]) == ""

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

    test "what is wrong with the cgroup itself is said before another lease":
      let shared = @[OtherWitness(path: Leaf, sameOwner: false)]
      let foreign = "it belongs to another user"
      check refusal(directory = foreign) == foreign
      check refusal(directory = foreign, others = shared) == foreign
      check "shared with another lease" in refusal(others = shared)

    test "a cgroup that another lease's tree shares is refused":
      for other in [Leaf, Leaf & "/sub", Root & "/group-1"]:
        checkpoint other
        check "shared with another lease" in refusal(others = @[
          OtherWitness(path: Root & "/x", sameOwner: true),
          OtherWitness(path: other, sameOwner: true)])

    test "another user's witness blocks only one that would hold it":
      for (other, blocks) in [(Leaf, true), (Leaf & "/sub", true),
          (Root & "/group-1", false)]:
        checkpoint other
        let said = refusal(others = @[
          OtherWitness(path: other, sameOwner: false)])
        check said == (if blocks: "it is shared with another lease" else: "")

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
        own, uint64(getuid()), [], problem)
      check witness.path == ""
      check problem == ""

    test "a client that has ended is in no cgroup":
      # This process is the child; the client is one that has exited. So the
      # next rule decides, which is the daemon's: it is this process too.
      # Unless the cgroup is not this user's (an ssh session's scope, a
      # service that root started): whose it is comes first.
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
        var info: Stat
        check stat(cstring(path), info) == 0
        var problem = ""
        discard registerWitness(path, own, processStartStamp(own), client,
          uint64(getuid()), [], problem)
        checkpoint problem
        check (if info.st_uid == getuid(): "the daemon is in it"
          else: "it belongs to another user") in problem

    test "a child of another user is refused":
      let own = uint64(getCurrentProcessId())
      var problem = ""
      let witness = registerWitness(Leaf, own, processStartStamp(own), own,
        uint64(getuid()) + 1, [], problem)
      check witness.path == ""
      check "runs as another user" in problem

    test "a directory of another user is refused":
      let path = "/sys/fs/cgroup/user.slice"
      var inode = 0'u64
      check directoryRefusal(path, uint64(getuid()), inode) ==
        (if not dirExists(path): "it cannot be read"
          elif getuid() == 0: "" else: "it belongs to another user")
      check (inode != 0) == (dirExists(path) and getuid() == 0)

    test "a directory that says nothing about its processes is refused":
      # Accepted, it would hold a lost lease as unreadable from the start.
      withDirectory(dir):
        var inode = 0'u64
        check directoryRefusal(dir, uint64(getuid()), inode) ==
          "it cannot be read"
        check inode == 0
        writeFile(dir / "cgroup.events", "populated 1\nfrozen 0\n")
        check directoryRefusal(dir, uint64(getuid()), inode) == ""
        check inode == inodeOf(dir)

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

    test "without the right to look, it is unreadable and not gone":
      # EACCES is no evidence that the directory is gone.
      if getuid() == 0:
        echo "SKIPPED: root may look everywhere"
        skip()
      else:
        withDirectory(dir):
          createDir(dir / "closed" / "leaf")
          let leaf = dir / "closed" / "leaf"
          let witness = LeaseWitness(path: leaf, inode: inodeOf(leaf))
          writeFile(leaf / "cgroup.events", "populated 0\n")
          check chmod(cstring(dir / "closed"), 0) == 0
          defer: discard chmod(cstring(dir / "closed"), 0o755)
          check witness.read == wrUnreadable

    test "an empty cgroup above settles one that cannot be read":
      withDirectory(dir):
        createDir(dir / "a" / "leaf")
        let leaf = dir / "a" / "leaf"
        let witness = LeaseWitness(path: leaf, inode: inodeOf(leaf))
        writeFile(dir / "cgroup.events", "populated 1\n")
        writeFile(dir / "a" / "cgroup.events", "populated 1\n")
        check witness.read == wrUnreadable
        writeFile(dir / "cgroup.events", "populated 0\n")
        check witness.read == wrEmpty
        writeFile(dir / "cgroup.events", "populated 1\n")
        writeFile(dir / "a" / "cgroup.events", "populated 0\n")
        check witness.read == wrEmpty
        # What the leaf itself says goes first.
        writeFile(leaf / "cgroup.events", "populated 1\n")
        check witness.read == wrPopulated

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
