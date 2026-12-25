## A LEASE FILE THE DAEMON CANNOT READ STOPS EVERY GRANT; ONE FROM ANOTHER
## BOOT IS DISCARDED (the user book's "Running leases across a restart").
##
## Why refusing is the rule: the file is the only account of children that
## outlived the daemon which leased them. A daemon that skipped a record it
## could not read, or a whole file of a newer format, would admit on top of
## exactly the processes the file exists to charge. So it grants nothing, and
## says which file and which version it found, until an administrator starts
## a release that reads it or removes it once no process leased under it
## runs. A file of another boot, by contrast, describes no process that can
## still run, so it is discarded.
##
## The file is `<socket>.leases`, beside the endpoint.
##
## THE FILE IS WRITTEN HERE, BYTE BY BYTE, FROM THE LAYOUT BELOW, and not
## through the daemon's own module. The layout is an on-disk contract kept
## across upgrades, so this test states it independently: a change to the
## implementation that moved a field would be a change to the contract, and
## it must fail here rather than be followed silently.
##
## Format version 1, host byte order (every supported host is little-endian):
##
## Header, `HeaderSize` = 256 bytes. The first four fields are fixed for
## every version, so a daemon can always read the magic, the version and the
## boot of a file it otherwise cannot read:
##
##   0  u64  magic "RQLEASE1"           (written last, release)
##   8  u32  format version
##  12  u32  header size
##  16  u64  boot id                     (`shm_lease/anchor.bootId`)
##  24  u64  daemon-run identifier
##  32  u64  owner pid, 40 u64 owner start time (the anchor)
##  48  u32  slot size, 52 u32 slot count, 56 u64 file size
##
## Slot `i` at `HeaderSize + i * SlotSize`:
##
##   0  u32  state: 0 free, 1 taken (granted, no child), 2 committed
##   4  u32  charged CPU, milli (the one mutable field; not checksummed)
##   8  u64  checksum: FNV-1a 64 over bytes [16, slot size)
##  16  u32  record version, 20 u32 fixed size (96: where the strings start)
##  24  u64  lease id, 32 u64 session id
##  40  u64  child pid, 48 u64 child start stamp
##  56  u64  memory bytes, 64 u64 hard memory limit
##  72  u64  owner id, 80 u8 owner kind, 81 u8 I/O class, 82 u8 purpose,
##      83 u8 priority, 84 u32 process count
##  88  u32  length of the string region, 92 u32 flags (4: entries follow)
##  96  machine id, class, label (each u16 length + bytes), u16 pool count,
##      then per pool u16 length + name + u32 units
##
## Record version 2 has a fixed size of 128: 96 u64 origin run, 104 u64
## origin lease, 112 u64 parent lease, 120 reserved.
##
## With flag 4, entries start where the string region ends, outside its
## length: each u16 kind, u16 length and the bytes; kind 0 or the end of the
## slot ends them.
##
## THE CASES:
##
## * a file whose format version is one above the daemon's: no request is
##   granted, not even one that fits the empty budget, and `runquota status`
##   names the file and the version found;
## * a version-1 file whose committed record fails validation (one byte of it
##   changed after its checksum was taken): the same;
## * CONTROL for the case above: the same record with its checksum intact is
##   READ -- it is charged against the budget while the process it names
##   lives, and released when it exits. Without this the corrupt case could
##   pass because the daemon could not parse the file at all;
## * a record with an entry of a kind this daemon does not know, in slots of
##   the size earlier releases write: read, charged, and the entry is still
##   there after two more daemons, each of which wrote its own file;
## * a record with an entry too long for the slots this daemon writes:
##   charged as without it, and status names the lease, the kind and why;
## * a record whose class is longer than a slot of the earliest releases
##   holds: refused, for the daemon could not copy it into its own file;
## * a record whose witness entry names no cgroup: charged, judged by its
##   child, and `runquota leases` says why it has no witness;
## * a record whose entry list is broken: charged in full all the same, and
##   status names the lease and what is wrong with the list;
## * NEGATIVE CONTROL (the milestone's): a file whose boot id is not the
##   current boot, holding a well-formed committed record of a live process,
##   is discarded, and the daemon grants at once.
##
## Then, for the refused file: removing it lifts the refusal ("removing the
## file once no process leased under it is still running").
##
## NO MOCKS: the built `runquotad` and `runquota`; the only thing made by
## hand is the file under test. POSIX only: the file is written through the
## POSIX rendezvous directory, and the Windows arm keeps it the same way
## (`--socket` path) but is not driven here.

when defined(posix):
  import std/[json, os, osproc, posix, strutils, unittest]

  from shm_lease/anchor import bootId, processStartTime

  import daemon_restart_fixture

  const
    Magic = 0x31455341454C5152'u64 ## "RQLEASE1"
    FormatVersion = 1'u32
    HeaderSize = 256
    SlotSize = 512
    SlotCount = 4
    FixedSize = 96
    StateCommitted = 2'u32
    OwnerKindProcess = 2'u8        ## `peerIdentityProcess`
    MiB = 1024'u64 * 1024'u64

  type Committed = object
    leaseId, sessionId, childPid, childStamp, memory, ownerId: uint64
    cpuMilli: uint32
    label: string
    class: string
    entries: string ## the list as it is on disk; given, the record is version 2

  proc putU16(buf: var string; off: int; v: uint16) =
    copyMem(addr buf[off], unsafeAddr v, 2)
  proc putU32(buf: var string; off: int; v: uint32) =
    copyMem(addr buf[off], unsafeAddr v, 4)
  proc putU64(buf: var string; off: int; v: uint64) =
    copyMem(addr buf[off], unsafeAddr v, 8)

  proc fnv1a64(buf: string; first, last: int): uint64 =
    result = 14695981039346656037'u64
    for i in first ..< last:
      result = (result xor uint64(ord(buf[i]))) * 1099511628211'u64

  proc leaseFileBytes(version: uint32; boot: uint64;
                      records: openArray[Committed];
                      slotSize = SlotSize): string =
    let size = HeaderSize + SlotCount * slotSize
    result = newString(size)
    result.putU32(8, version)
    result.putU32(12, uint32(HeaderSize))
    result.putU64(16, boot)
    result.putU64(24, 0x0123456789ABCDEF'u64)
    result.putU64(32, uint64(getpid()))
    result.putU64(40, processStartTime(int(getpid())))
    result.putU32(48, uint32(slotSize))
    result.putU32(52, uint32(SlotCount))
    result.putU64(56, uint64(size))
    for i, record in records:
      let s = HeaderSize + i * slotSize
      result.putU32(s + 4, record.cpuMilli)
      let fixedSize = if record.entries.len > 0: 128 else: FixedSize
      result.putU32(s + 16, if record.entries.len > 0: 2'u32 else: 1'u32)
      result.putU32(s + 20, uint32(fixedSize))
      result.putU64(s + 24, record.leaseId)
      result.putU64(s + 32, record.sessionId)
      result.putU64(s + 40, record.childPid)
      result.putU64(s + 48, record.childStamp)
      result.putU64(s + 56, record.memory)
      result.putU64(s + 64, 0'u64)
      result.putU64(s + 72, record.ownerId)
      result[s + 80] = char(OwnerKindProcess)
      result[s + 81] = char(0) # ioNormal
      result[s + 82] = char(0) # leasePurposeWork
      result[s + 83] = char(0) # priorityNormal
      result.putU32(s + 84, 1'u32)
      var v = s + fixedSize
      for text in ["local", record.class, record.label]:
        result.putU16(v, uint16(text.len))
        v += 2
        for ch in text:
          result[v] = ch
          inc v
      result.putU16(v, 0'u16) # no pools
      v += 2
      result.putU32(s + 88, uint32(v - (s + fixedSize)))
      result.putU32(s + 92, if record.entries.len > 0: 4'u32 else: 0'u32)
      # Behind the strings and not in their length; the checksum covers them.
      for i, c in record.entries: result[v + i] = c
      result.putU64(s + 8, fnv1a64(result, s + 16, s + slotSize))
      result.putU32(s, StateCommitted)
    result.putU64(0, Magic)

  proc corruptRecordLabel(bytes: var string; slot: int) =
    ## Change one byte of the slot's label after its checksum was taken.
    let at = HeaderSize + slot * SlotSize + FixedSize + 2 + "local".len + 2 + 2
    bytes[at] = char(ord(bytes[at]) xor 0x20)

  proc liveRecord(childPid: int): Committed =
    Committed(leaseId: 7, sessionId: 3, childPid: uint64(childPid),
      childStamp: processStartTime(childPid), memory: 1024'u64 * MiB,
      ownerId: uint64(getuid()), cpuMilli: 8000, label: "crafted")

  proc installLeaseFile(scene: var RestartScene; bytes: string) =
    ## Create the rendezvous directory with the daemon's own create-and-verify
    ## code (`prepareEndpointDir`), then put the file in place owner-only, as
    ## the daemon writes it.
    ##
    ## NO DAEMON RUNS HERE, so the case's own daemon is the first and only
    ## one on its endpoint. This used to start and stop a throwaway daemon to
    ## create the directory; a private daemon refuses an endpoint that
    ## already exists, so a stop of that daemon which left its socket failed
    ## the case with "private RunQuota endpoint already exists" (once, on a
    ## loaded CI host), with nothing to say which daemon left the path.
    if not dirExists(scene.endpointDir):
      scene.prepareEndpointDir()
    let path = scene.leaseFilePath
    let staging = path & ".test"
    writeFile(staging, bytes)
    setFilePermissions(staging, {fpUserRead, fpUserWrite})
    moveFile(staging, path)

  proc leaseFileStatus(scene: RestartScene): JsonNode =
    let text = scene.statusText()
    try:
      result = parseJson(text){"lease_file"}
    except CatchableError:
      result = nil
    if result.isNil:
      checkpoint "status has no lease_file member: " & text[0 ..< min(400,
        text.len)]
      result = newJObject()

  proc requestHeld(scene: RestartScene; cpuMilli: int): bool =
    ## Whether a request for `cpuMilli` stays ungranted for the window.
    let request = scene.startRunquota(acquireArgs("B", ["true"],
      cpuMilli = cpuMilli))
    defer: killAndClose(request)
    sleep(NotGrantedWindowMillis)
    result = request.running
    if not result:
      checkpoint "B finished: exit " & $request.peekExitCode() & ": " &
        request.output

  proc requestGranted(scene: RestartScene; cpuMilli: int): bool =
    let request = scene.startRunquota(acquireArgs("B", ["true"],
      cpuMilli = cpuMilli))
    defer: killAndClose(request)
    result = request.finishedWithin(GrantBudgetMillis) and
      request.peekExitCode() == 0
    if not result:
      checkpoint "B: " & request.output

  suite "an unreadable lease file grants nothing":
    test "a lease file one version above the daemon's refuses every grant " &
        "and is named in status":
      var scene = newScene("rqlfv")
      defer: scene.cleanup()
      scene.installLeaseFile(leaseFileBytes(FormatVersion + 1, bootId(), []))
      scene.startDaemon()
      # One CPU of an empty 8-CPU budget: only the refusal can hold it.
      check scene.requestHeld(1000)
      let status = scene.leaseFileStatus()
      checkpoint "lease_file: " & $status
      check status{"path"}.getStr() == scene.leaseFilePath
      check status{"state"}.getStr() == "refused"
      check status{"found_version"}.getInt() == int(FormatVersion + 1)
      let log = scene.stopDaemon()
      checkpoint "daemon output:\n" & log
      check scene.leaseFilePath in log
      # The daemon left the file it could not read in place.
      check fileExists(scene.leaseFilePath)

    test "a committed record that fails validation refuses every grant":
      var scene = newScene("rqlfr")
      defer: scene.cleanup()
      let child = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(child)
      var bytes = leaseFileBytes(FormatVersion, bootId(),
        [liveRecord(child.processID)])
      bytes.corruptRecordLabel(0)
      scene.installLeaseFile(bytes)
      # THIS CASE'S DAEMON IS THE FIRST ON ITS ENDPOINT: nothing is at the
      # socket path and no daemon has held the lifetime lock. A private
      # daemon refuses an endpoint that already exists, so a daemon run
      # before this one (installing the file used to start and stop one)
      # is a second daemon on the path, and a stop of it that left its
      # socket once failed this case with "private RunQuota endpoint
      # already exists".
      check not pathExists(scene.socket)
      check not pathExists(scene.socket & ".lock")
      scene.startDaemon()
      check scene.requestHeld(1000)
      let status = scene.leaseFileStatus()
      checkpoint "lease_file: " & $status
      check status{"path"}.getStr() == scene.leaseFilePath
      check status{"state"}.getStr() == "refused"
      check status{"found_version"}.getInt() == int(FormatVersion)
      # REMOVING THE FILE RESOLVES IT, with the daemon still running: the
      # next admission decision finds no file and grants again.
      removeFile(scene.leaseFilePath)
      check scene.requestGranted(1000)
      check scene.leaseFileStatus(){"state"}.getStr() == "open"

    test "a lease file that cannot be created grants nothing, and the " &
        "daemon recovers once it can be":
      # The daemon grants nothing it cannot record before it answers. Here
      # the file cannot be created: a refused file is replaced by a non-empty
      # directory of the same name, so the final rename of the new file
      # fails, as a full or read-only file system would fail it. (Taking
      # write permission off the endpoint directory instead would fail the
      # client's own trust check of that directory first.) Each admission
      # decision retries; once the directory is gone the next one creates
      # the file and grants. The CONTROL is the case above, where the same
      # removal, with nothing in the file's place, grants at once.
      var scene = newScene("rqlfu")
      defer: scene.cleanup()
      scene.installLeaseFile(leaseFileBytes(FormatVersion + 1, bootId(), []))
      scene.startDaemon()
      check scene.requestHeld(1000)
      removeFile(scene.leaseFilePath)
      createDir(scene.leaseFilePath)
      writeFile(scene.leaseFilePath / "occupied", "x")
      check scene.requestHeld(1000)
      let status = scene.leaseFileStatus()
      checkpoint "lease_file: " & $status
      check status{"state"}.getStr() == "unavailable"
      check "Is a directory" in status{"reason"}.getStr()
      # Only the directory is there: every failed attempt took its
      # temporary file away again.
      var strays = 0
      for kind, path in walkDir(scene.endpointDir):
        if ".leases.tmp." in path: inc strays
      check strays == 0
      removeDir(scene.leaseFilePath)
      check scene.requestGranted(1000)
      check scene.leaseFileStatus(){"state"}.getStr() == "open"
      check fileExists(scene.leaseFilePath)

    test "control: the same record intact is read and charged while its " &
        "process lives":
      var scene = newScene("rqlfc")
      defer: scene.cleanup()
      let child = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(child)
      scene.installLeaseFile(leaseFileBytes(FormatVersion, bootId(),
        [liveRecord(child.processID)]))
      scene.startDaemon()
      let status = scene.leaseFileStatus()
      checkpoint "lease_file: " & $status
      check status{"state"}.getStr() == "open"
      check status{"recharged"}.getInt() == 1
      # The record charges the whole CPU budget: a request for all of it
      # waits while the process lives, and is granted once it is gone.
      check scene.requestHeld(8000)
      killAndClose(child)
      check scene.requestGranted(8000)

    test "an entry of an unknown kind is carried from daemon to daemon":
      var scene = newScene("rqlfe")
      defer: scene.cleanup()
      let child = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(child)
      const Entry = "\x40\x9C\x0B\x00carried-on!"
      var record = liveRecord(child.processID)
      record.entries = Entry
      scene.installLeaseFile(leaseFileBytes(FormatVersion, bootId(), [record]))
      check Entry in readFile(scene.leaseFilePath)
      # Three daemons in a row: the first reads the crafted file, the others
      # each read what the one before them wrote.
      for run in 1 .. 3:
        checkpoint "daemon " & $run
        scene.startDaemon()
        let status = scene.leaseFileStatus()
        checkpoint "lease_file: " & $status
        check status{"state"}.getStr() == "open"
        check status{"recharged"}.getInt() == 1
        check status{"entries_missing", "affected"}.getInt(-1) == 0
        check Entry in readFile(scene.leaseFilePath)
        if run == 3: check scene.requestHeld(8000)
        scene.crashDaemon()

    test "an entry too long for the daemon's own file is named":
      # In a file with larger slots, as a later release might write one. The
      # lease is charged; what its entry said is lost to the next daemon.
      var scene = newScene("rqlfw")
      defer: scene.cleanup()
      let child = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(child)
      var record = liveRecord(child.processID)
      const Kept = "\x41\x9C\x04\x00kept"
      record.entries = "\x40\x9C\xE8\x03" & repeat('x', 1000) & Kept
      scene.installLeaseFile(leaseFileBytes(FormatVersion, bootId(), [record],
        slotSize = 2048))
      scene.startDaemon()
      let status = scene.leaseFileStatus()
      checkpoint "lease_file: " & $status
      check status{"state"}.getStr() == "open"
      check status{"recharged"}.getInt() == 1
      let missing = status{"entries_missing"}
      check missing{"affected"}.getInt() == 1
      check missing{"leases"}.len == 1
      if missing{"leases"}.len == 1:
        check $missing{"leases"}[0]{"kinds_left_out"} == "[40000]"
        check missing{"leases"}[0]{"problem"}.getStr() ==
          "no room in the lease's record"
      # The one behind it fits, and is there.
      let written = readFile(scene.leaseFilePath)
      check Kept in written and "xxxx" notin written
      check scene.requestHeld(8000)

    test "a broken entry list leaves the lease charged and is named":
      var scene = newScene("rqlfl")
      defer: scene.cleanup()
      let child = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(child)
      var record = liveRecord(child.processID)
      record.entries = "\x40\x9C\xFF\xFFtoo long"
      scene.installLeaseFile(leaseFileBytes(FormatVersion, bootId(), [record]))
      scene.startDaemon()
      let status = scene.leaseFileStatus()
      checkpoint "lease_file: " & $status
      check status{"state"}.getStr() == "open"
      check status{"recharged"}.getInt() == 1
      let missing = status{"entries_missing"}
      check missing{"affected"}.getInt() == 1
      let leases = scene.leasesJson()
      checkpoint "leases: " & $leases
      if missing{"leases"}.len == 1:
        let named = missing{"leases"}[0]
        check leases{"leases"}.len == 1
        check named{"lease_id"}.getInt(-1) ==
          leases{"leases"}[0]{"id"}.getInt(-2)
        check named{"kinds_left_out"}.len == 0
        check "entry kind 40000" in named{"problem"}.getStr()
      else:
        check missing{"leases"}.len == 1
      check scene.requestHeld(8000)
      killAndClose(child)
      check scene.requestGranted(8000)
      check scene.leaseFileStatus(){"entries_missing", "affected"}.getInt(-1) ==
        0

    test "a class or machine id longer than any release writes is refused":
      # In a file with larger slots, as only a crafted or damaged one can
      # hold it. Copied into the daemon's own slot it would run over the
      # next one. Two records, so that there is a next one.
      let child = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(child)
      # What a 512-byte slot has room for beside "local", per version.
      for (entries, longest) in [("", 403), ("\x40\x9C\x04\x00kept", 371)]:
        for extra in [0, 1, 900]:
          checkpoint "class of " & $(longest + extra) & " bytes, entries: " &
            $(entries.len > 0)
          var scene = newScene("rqlfm")
          defer: scene.cleanup()
          var long = liveRecord(child.processID)
          long.class = repeat('c', longest + extra)
          long.entries = entries
          long.cpuMilli = 4000
          var other = liveRecord(child.processID)
          other.leaseId = 8
          other.cpuMilli = 4000
          scene.installLeaseFile(leaseFileBytes(FormatVersion, bootId(),
            [long, other], slotSize = 2048))
          scene.startDaemon()
          let status = scene.leaseFileStatus()
          checkpoint "lease_file: " & $status
          if extra == 0:
            check status{"state"}.getStr() == "open"
            check status{"recharged"}.getInt() == 2
          else:
            check status{"state"}.getStr() == "refused"
            check "machine id and class" in status{"reason"}.getStr()

    test "a witness entry that names no cgroup is shown and not used":
      var scene = newScene("rqlfn")
      defer: scene.cleanup()
      let child = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(child)
      var record = liveRecord(child.processID)
      # Kind 1, sixteen bytes: an inode, and a path outside the cgroup mount.
      record.entries = "\x01\x00\x10\x0012345678/tmp/abc"
      scene.installLeaseFile(leaseFileBytes(FormatVersion, bootId(), [record]))
      scene.startDaemon()
      check scene.leaseFileStatus(){"recharged"}.getInt() == 1
      let leases = scene.leasesJson()
      checkpoint "leases: " & $leases
      check leases{"leases"}.len == 1
      if leases{"leases"}.len == 1:
        let witness = leases{"leases"}[0]{"witness"}
        check witness{"path"}.getStr("absent") == ""
        check "holds no cgroup" in witness{"problem"}.getStr()
        check witness{"waiting_for"}.getStr() == "child"
      # Charged by its child alone, and that entry is not written again.
      check "/tmp/abc" notin readFile(scene.leaseFilePath)
      check scene.requestHeld(8000)
      killAndClose(child)
      check scene.requestGranted(8000)

    test "negative control: a lease file of another boot is discarded and " &
        "the daemon grants at once":
      var scene = newScene("rqlfb")
      defer: scene.cleanup()
      let child = startProcess("sleep", args = ["120"], options = {poUsePath})
      defer: killAndClose(child)
      scene.installLeaseFile(leaseFileBytes(FormatVersion,
        bootId() xor 0x5A5A_0000_0000_0000'u64,
        [liveRecord(child.processID)]))
      scene.startDaemon()
      check scene.requestGranted(8000)
      let status = scene.leaseFileStatus()
      checkpoint "lease_file: " & $status
      check status{"state"}.getStr() == "open"
      check status{"recharged"}.getInt() == 0
else:
  import ../support/reasoned_skip
  platformUnavailable(
    "t_unreadable_lease_file_grants_nothing", "POSIX",
    "the file is placed through the POSIX rendezvous directory")
