## A guest link that never attaches cannot keep a slot of the host's link
## listener.
##
## The listener holds at most 256 links. A connection that never sends
## `MachineLink` (silent, or trickling bytes) is closed when its handshake
## deadline runs out, so a full listener frees its slots and the next guest
## links. A link that attached has no deadline.
##
## The cases run the REAL listener thread (`vmLinkListenerMain`) over the
## real daemon ledger. Only the transport differs: the listener accepts from
## a Unix stream socket, because a vsock connection to the host needs a
## guest (or a `vsock_loopback` the kernel of a CI host does not load). The
## accept reports the CID of the VM registered here for every connection,
## so `MachineLink` attaches exactly as a guest's would.
##
## The last case runs the REAL guest link thread (`runquota_daemon/
## host_link`) against that listener: a guest too slow for the deadline is
## closed, tries again by itself, and links. Until then the host charges
## the VM its full shape, as for any unlinked VM.
##
## LINUX ONLY, AT COMPILE TIME. What the cases drive exists only
## `when defined(linux)`: the listener's `startVmLinkListenerOnFd`,
## `vmLinkAccept` and `vmLinkHandshakeMillis`, the guest link's
## `hostLinkConnect`, `runquota_ipc/vsock`'s `writeAllFd`, and `accept4`
## (Linux and the BSDs, not macOS). So on macOS and Windows the cases are not
## compiled at all, and the file reports one capability record instead
## (`tests/support/reasoned_skip`). A run-time `quit(0)` is not enough: the
## code below it is still compiled there.

when defined(linux):
  import std/[atomics, importutils, locks, os, posix, strutils, tables, times,
    unittest]

  import runquota_core
  import runquota_protocol
  import runquota_daemon {.all.}
  import runquota_daemon/host_config
  import runquota_daemon/host_link {.all.}
  import runquota_ipc
  import runquota_ipc/vsock

  privateAccess(SharedDaemon)

  const
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    VmCpu = 2000'u32
    TestCid = 42'u32
    DeadlineMillis = 2000'i64
    Slots = 256

  proc testAccept(listener: cint; peerCid: var uint32): cint {.nimcall,
      gcsafe.} =
    let fd = accept4(SocketHandle(listener), nil, nil, SOCK_CLOEXEC)
    if cint(fd) < 0:
      return -1
    peerCid = TestCid
    cint(fd)

  proc unixListener(path: string): cint =
    result = cint(socket(AF_UNIX, SOCK_STREAM or SOCK_CLOEXEC, 0))
    doAssert result >= 0
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    doAssert path.len < address.sun_path.len
    for i, c in path: address.sun_path[i] = c
    doAssert bindSocket(SocketHandle(result), cast[ptr SockAddr](addr address),
      SockLen(sizeof(address))) == 0
    doAssert listen(SocketHandle(result), cint(Slots * 2)) == 0

  proc connectTo(path: string): cint =
    result = cint(socket(AF_UNIX, SOCK_STREAM or SOCK_CLOEXEC, 0))
    doAssert result >= 0
    var address: Sockaddr_un
    address.sun_family = TSa_Family(AF_UNIX)
    for i, c in path: address.sun_path[i] = c
    doAssert connect(SocketHandle(result), cast[ptr SockAddr](addr address),
      SockLen(sizeof(address))) == 0

  var
    guestPath = ""
    guestConnects: Atomic[int]

  proc slowFirstConnect(cid, port: uint32): cint {.nimcall, gcsafe.} =
    ## The guest's connect: the first time, the guest stalls after the host
    ## has accepted it for longer than the deadline before it can send
    ## `MachineLink` -- a healthy guest on a crowded host. Later tries are
    ## prompt.
    {.cast(gcsafe).}:
      result = connectTo(guestPath)
      if guestConnects.fetchAdd(1) == 0:
        sleep(int(DeadlineMillis) + 1000)

  proc closedWithin(fd: cint; millis: int): bool =
    ## Whether the listener closed this connection within `millis` (a read
    ## returns end of file).
    let deadline = epochTime() + float(millis) / 1000.0
    while epochTime() < deadline:
      var p = TPollfd(fd: fd, events: POLLIN)
      if poll(addr p, 1, 50) > 0:
        var b: char
        let n = posix.read(fd, addr b, 1)
        if n == 0: return true
        if n < 0 and osLastError().int32 notin [EAGAIN, EINTR]: return true
    false

  proc readExact(fd: cint; size: int; millis: int): string =
    let deadline = epochTime() + float(millis) / 1000.0
    while result.len < size and epochTime() < deadline:
      var p = TPollfd(fd: fd, events: POLLIN)
      if poll(addr p, 1, 50) > 0:
        var chunk = newString(size - result.len)
        let n = posix.read(fd, addr chunk[0], chunk.len)
        if n <= 0: break
        result.add(chunk[0 ..< n])

  proc link(fd: cint): MachineLinkedMessage =
    ## Send `MachineLink` as a guest does and read the answer.
    let frame = encodeFrame(rqMachineLink, 0'u16, 1'u64, encodeMachineLink(
      MachineLinkMessage(guestVersion: "test", name: "vm",
        budgetCpuMilli: VmCpu, grantedCpuMilli: 0'u32)))
    doAssert writeAllFd(fd, frame, 1000)
    let head = readExact(fd, int(RqspHeaderLen), 5000)
    doAssert head.len == int(RqspHeaderLen), "no MachineLinked header"
    var header: FrameHeader
    doAssert decodeFrameHeader(head, header)
    let payload = readExact(fd, int(header.payloadLen), 5000)
    doAssert decodeMachineLinked(payload, result)

  proc vmCpuCharged(): uint32 =
    acquire(sharedDaemon.lock)
    try:
      for id in sharedDaemon.daemon.virtualMachines.keys:
        result = sharedDaemon.daemon.leases[id].resources.cpu.value
    finally:
      release(sharedDaemon.lock)

  proc counters(): tuple[refused, timedOut: uint64; linked: bool] =
    acquire(sharedDaemon.lock)
    try:
      result.refused = sharedDaemon.daemon.vmLinksRefused
      result.timedOut = sharedDaemon.daemon.vmLinksTimedOut
      for row in sharedDaemon.daemon.virtualMachines.values:
        result.linked = result.linked or row.linkId != 0'u64
    finally:
      release(sharedDaemon.lock)

  # One daemon, one registered and started VM, the listener on a Unix socket.
  let root = getTempDir() / ("rq-vm-link-deadline-" & $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  writeFile(root / "runquotad.toml", "schema = \"runquota.host-config.v1\"\n")
  writeFile(root / "cpu",
    "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" &
    "full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n")
  var config = defaultDaemonConfig(unixEndpoint(root / "d.sock"))
  config.hostIdentityFilePath = root / "host-id"
  config.cpuSlots = milliCpu(4000)
  config.memoryBytes = bytes(16'u64 * GiB)
  config.builtinCpuSlots = milliCpu(4000)
  config.builtinMemoryBytes = bytes(16'u64 * GiB)
  config.estimateDbPath = root / "estimates.db"
  config.observationDbPath = root / "observations.db"
  config.hostConfigPath = root / "runquotad.toml"
  config.writeStatsDisabled = true
  config.resolveBudget(readHostConfig(config.hostConfigPath))
  config.cpuPressureFile = root / "cpu"
  config.loadFile = root / "load"
  # Memory of its own too: the host's free memory must not decide whether the
  # VM's lease is granted here. 32 GiB, all of it available.
  createDir(root / "proc")
  writeFile(root / "proc" / "meminfo",
    "MemTotal:       " & $(32'u64 * 1024 * 1024) & " kB\n" &
    "MemFree:        " & $(32'u64 * 1024 * 1024) & " kB\n" &
    "MemAvailable:   " & $(32'u64 * 1024 * 1024) & " kB\n")
  config.procRoot = root / "proc"
  initLock(sharedDaemon.lock)
  sharedDaemon.daemon = initDaemon(config)
  block:
    var d = addr sharedDaemon.daemon
    d.sessions[1'u64] = SessionRow(id: sessionId(1'u64), name: "s",
      peer: PeerIdentity(kind: peerIdentityUser,
        processId: uint64(getCurrentProcessId()), userId: 1001'u64,
        groupId: 1001'u64))
    let lease = d[].createQueuedLease(sessionId(1'u64), d.nextLeaseId, "vm", "",
      resourceVector(milliCpu(VmCpu), bytes(2'u64 * GiB)), priorityNormal,
      leasePurposeWork)
    let id = lease.id.value
    d.virtualMachines[id] = VirtualMachineRow(leaseId: id, name: "vm",
      shapeCpuMilli: VmCpu, memoryBytes: 2'u64 * GiB)
    discard d[].tryPromoteQueued()
    doAssert d[].startVirtualMachine(id, uint64(getCurrentProcessId()),
      vmLinkVsock, TestCid) == ""
  # Filling every slot takes two descriptors a link plus some: raise the soft
  # open-file limit to what is needed, up to the hard limit. A host whose hard
  # limit is below that cannot run this test, and that is a FAILURE, not a skip.
  var limit: RLimit
  doAssert getrlimit(RLIMIT_NOFILE, limit) == 0
  let needed = Slots * 2 + 64
  if int(limit.rlim_cur) < needed:
    if int(limit.rlim_max) < needed:
      echo "[FAILED] t_vm_link_handshake_deadline: the hard open-file limit " &
        $limit.rlim_max & " is below the " & $needed & " this test needs"
      quit(1)
    limit.rlim_cur = typeof(limit.rlim_cur)(needed)
    doAssert setrlimit(RLIMIT_NOFILE, limit) == 0
  let path = root / "l.sock"
  vmLinkAccept = testAccept
  vmLinkHandshakeMillis = DeadlineMillis
  doAssert startVmLinkListenerOnFd(unixListener(path)) == ""

  var linked = cint(-1)

  suite "a link that never attaches cannot keep a slot":
    test "all slots taken by silent connections: the next is refused, the " &
        "deadline frees them, and a guest then links":
      let before = counters()
      var silent: seq[cint] = @[]
      for i in 1 .. Slots:
        silent.add(connectTo(path))
      sleep(200)
      # Every slot is taken: the next connection is closed at once.
      let extra = connectTo(path)
      check extra.closedWithin(1000)
      discard posix.close(extra)
      check counters().refused == before.refused + 1'u64
      # At the deadline every silent connection is closed, and counted.
      # One wait for all of them: the last was accepted last, so by its
      # deadline plus a margin every one is due.
      let due = epochTime() + float(DeadlineMillis) / 1000.0 + 5.0
      var closed = 0
      for fd in silent:
        let left = max(50, int((due - epochTime()) * 1000.0))
        if fd.closedWithin(left): inc closed
        discard posix.close(fd)
      check closed == Slots
      check counters().timedOut == before.timedOut + uint64(Slots)
      # The slots are free: a guest links.
      linked = connectTo(path)
      let answer = linked.link()
      checkpoint "MachineLinked: " & answer.diagnostic.message
      check answer.accepted
      check counters().linked

    test "an attached link has no deadline":
      require linked >= 0
      let timedOut = counters().timedOut
      check not linked.closedWithin(int(DeadlineMillis) * 2)
      check counters().linked
      check counters().timedOut == timedOut

    test "a connection that trickles bytes but never links is closed at " &
        "the deadline too":
      let before = counters().timedOut
      let fd = connectTo(path)
      let frame = encodeFrame(rqMachineLink, 0'u16, 2'u64, encodeMachineLink(
        MachineLinkMessage(guestVersion: "slow", budgetCpuMilli: VmCpu)))
      let started = epochTime()
      var sent = 0
      while sent < frame.len - 1 and
          epochTime() - started < float(DeadlineMillis) / 1000.0 + 2.0:
        # MSG_NOSIGNAL: once the listener has closed it, a write must fail,
        # not raise SIGPIPE in the test.
        if send(SocketHandle(fd), unsafeAddr frame[sent], 1, MSG_NOSIGNAL) != 1:
          break
        inc sent
        sleep(100)
      check fd.closedWithin(3000)
      check epochTime() - started < float(DeadlineMillis) / 1000.0 + 3.0
      check counters().timedOut == before + 1'u64
      discard posix.close(fd)

    test "a guest closed at the deadline tries again by itself and links; " &
        "until then its VM is charged the full shape":
      # The link of the first case ends; the VM is unlinked again.
      if linked >= 0:
        discard posix.close(linked)
        linked = -1
      let unlinkedBy = epochTime() + 5.0
      while counters().linked and epochTime() < unlinkedBy: sleep(50)
      require not counters().linked
      check vmCpuCharged() == VmCpu
      let before = counters().timedOut
      guestPath = path
      hostLinkConnect = slowFirstConnect
      require startHostLink(2'u32, 1'u32, "vm", "test", VmCpu, 2'u64 * GiB,
        0, 0'u32) == ""
      # First try: closed at the deadline. The guest waits 1 s and tries
      # again; the second try links.
      var chargedFull = true
      let by = epochTime() + float(DeadlineMillis) / 1000.0 + 15.0
      while not hostLinkJson().contains("\"state\":\"linked\"") and
          epochTime() < by:
        if not counters().linked and vmCpuCharged() != VmCpu:
          chargedFull = false
        sleep(50)
      let status = hostLinkJson()
      checkpoint "guest link: " & status
      check status.contains("\"state\":\"linked\"")
      check chargedFull
      check guestConnects.load() >= 2
      check counters().timedOut == before + 1'u64
      check counters().linked
      # Linked, the idle guest's VM is lowered: the delay only postponed it.
      let loweredBy = epochTime() + 5.0
      while vmCpuCharged() != 0'u32 and epochTime() < loweredBy: sleep(50)
      check vmCpuCharged() == 0'u32
      stopHostLink()

  suite "a link whose first frame is wrong, malformed or too large is " &
      "refused, and counted before it is closed":
    proc refusedFor(bytes: string): tuple[closed: bool; counted: uint64] =
      let before = counters().refused
      let fd = connectTo(path)
      doAssert writeAllFd(fd, bytes, 1000)
      result.closed = fd.closedWithin(2000)
      # Read at once after the close: counted before it, or not at all.
      result.counted = counters().refused - before
      discard posix.close(fd)

    test "a first frame that is not MachineLink":
      let r = refusedFor(encodeFrame(rqMachineReport, 0'u16, 1'u64,
        encodeMachineReport(MachineReportMessage(sequence: 1'u64))))
      check r.closed
      check r.counted == 1'u64

    test "a first frame whose header is malformed":
      let r = refusedFor(repeat('x', int(RqspHeaderLen)))
      check r.closed
      check r.counted == 1'u64

    test "a first frame over the link's frame limit":
      let r = refusedFor(encodeFrame(rqMachineLink, 0'u16, 1'u64,
        repeat('\0', MaxLinkFrameBytes)))
      check r.closed
      check r.counted == 1'u64

  if linked >= 0: discard posix.close(linked)
  stopVmLinkListener()
  removeDir(root)
else:
  import ../../../tests/support/reasoned_skip
  platformUnavailable(
    "t_vm_link_handshake_deadline", "Linux",
    "the host link listener and the guest link are vsock code, which " &
      "runquota_daemon and runquota_ipc build only on Linux")
