## `runquota vm hold` keeps its lease when the daemon refuses a report of
## the VM's process, and releases only once that process has exited.
##
## The holder tells the daemon the VM's process with `VirtualMachineStarted`:
## once at the start, and again after each restart in place its probe
## finds. When the daemon refuses such a report, the process it named may
## run all the same, and the lease is what counts it. The holder used to
## release at once on a refused first report, and to stop holding when a
## restart's report was refused, leaving a running VM counted by nobody.
## It now keeps the lease -- at its full shape, as the daemon knows no
## process of it -- watches the process itself, and releases when it has
## exited. No `started` is printed for a refused first report, and the exit
## status is 1.
##
## THE REFUSAL IS PLANTED BY A RELAY. This binary, in a role
## (`RelayRole`), listens on a socket of its own and passes every RQSP frame
## between the holder and a real private `runquotad`, unchanged, except the
## `VirtualMachineStarted` frames whose ordinals it is given: those it
## answers itself with the RQSP `Error` frame a daemon sends for a refusal.
## No real daemon can be made to refuse a valid report on demand. The
## CONTROL runs the same relay with nothing refused: the holder starts and
## ends as it does with no relay. Everything else is the shipped CLI and a
## real `runquotad` on a scratch socket (`private_daemon_fixture`); the
## "VM" is a `sleep` child of this test, and the daemon reads its memory
## figures from a scratch `/proc` (`RUNQUOTA_PROC_ROOT`).

when defined(linux):
  import std/[net, os, osproc, posix, streams, strtabs, strutils, times,
              unittest]

  import runquota_core
  import runquota_ipc
  import runquota_protocol
  import daemon_binary
  import private_daemon_fixture

  const
    KiB = 1024'u64
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    GraceSec = 3
    RelayRole = "RUNQUOTA_TEST_VM_REPORT_RELAY"
      ## This binary as the relay: "<relay socket>\n<daemon socket>\n<the
      ## ordinals of the VirtualMachineStarted frames to refuse, comma
      ## separated, counted per connection from 1>".

  if existsEnv(RelayRole):
    let parts = getEnv(RelayRole).split('\n')
    let relayPath = parts[0]
    let daemonPath = parts[1]
    var refuse: seq[int] = @[]
    for item in parts[2].split(','):
      if item.len > 0: refuse.add(parseInt(item))
    var listener = bindEndpoint(unixEndpoint(relayPath))
    writeFile(relayPath & ".ready", "")
    while true:
      var client = acceptConnection(listener)
      var upstream = connectEndpoint(unixEndpoint(daemonPath))
      var reports = 0
      var diag = okDiagnostic()
      block serving:
        while true:
          # Poll the kernel only when neither socket holds bytes already
          # read into its buffer (`runquota_ipc.readExactSocket`).
          var fromClient = client.socket.hasDataBuffered()
          var fromDaemon = upstream.socket.hasDataBuffered()
          if not fromClient and not fromDaemon:
            var fds = [
              TPollfd(fd: cast[cint](client.socket.getFd()), events: POLLIN),
              TPollfd(fd: cast[cint](upstream.socket.getFd()), events: POLLIN)]
            if poll(addr fds[0], Tnfds(2), -1) < 0:
              if osLastError().int32 == EINTR: continue
              break serving
            fromClient = fds[0].revents != 0
            fromDaemon = fds[1].revents != 0
          if fromClient:
            var frame: RqspFrame
            if not client.receiveFrame(frame, diag, 5_000): break serving
            if frame.header.messageKind == rqVirtualMachineStarted:
              inc reports
              if reports in refuse:
                let payload = encodeProtocolError(ProtocolErrorMessage(
                  diagnostic: diagnostic(diagInvalidArgument,
                    "the relay refuses this report")))
                if client.writeFrame(encodeFrame(rqError,
                    FrameFlagResponse or FrameFlagError,
                    frame.header.requestId, payload), diag, 5_000) !=
                    frameWritten:
                  break serving
                continue
            if upstream.writeFrame(encodeFrame(frame.header.messageKind,
                frame.header.flags, frame.header.requestId, frame.payload),
                diag, 5_000) != frameWritten:
              break serving
          if fromDaemon:
            var frame: RqspFrame
            if not upstream.receiveFrame(frame, diag, 5_000): break serving
            if client.writeFrame(encodeFrame(frame.header.messageKind,
                frame.header.flags, frame.header.requestId, frame.payload),
                diag, 5_000) != frameWritten:
              break serving
      client.close()
      upstream.close()

  let root = scratchDir("rqvmrefused")
  let socket = root / "d.sock"
  let env = privateEnv(socket)
  let procRoot = root / "proc"
  createDir(procRoot)
  writeFile(procRoot / "meminfo",
    "MemTotal:       " & $(32'u64 * GiB div KiB) & " kB\n" &
    "MemFree:        " & $(16'u64 * GiB div KiB) & " kB\n" &
    "MemAvailable:   " & $(30'u64 * GiB div KiB) & " kB\n" &
    "Buffers:          10240 kB\n" &
    "Cached:          204800 kB\n")
  let daemonEnv = newStringTable(modeCaseSensitive)
  for key, value in env.pairs: daemonEnv[key] = value
  daemonEnv["RUNQUOTA_PROC_ROOT"] = procRoot
  let daemon = launchOwned(root, socket, daemonEnv,
    daemonArgs(root, socket, ["--cpu-milli", "8000",
      "--memory-bytes", $(8'u64 * GiB)]))

  proc startRelay(name, refuse: string): (Process, StringTableRef) =
    ## A relay at its own socket in front of the daemon, and the holder's
    ## environment that reaches the daemon through it.
    let relaySocket = root / (name & ".sock")
    var relayEnv = newStringTable(modeCaseSensitive)
    for key, value in env.pairs: relayEnv[key] = value
    relayEnv[RelayRole] = relaySocket & "\n" & socket & "\n" & refuse
    let relay = startProcess(getAppFilename(), env = relayEnv,
      options = {poParentStreams})
    var waited = 0
    while not fileExists(relaySocket & ".ready") and waited < 10_000:
      sleep(20)
      waited += 20
    var holderEnv = newStringTable(modeCaseSensitive)
    for key, value in env.pairs: holderEnv[key] = value
    holderEnv["RUNQUOTA_SOCKET"] = relaySocket
    (relay, holderEnv)

  proc stopRelay(relay: Process) =
    relay.terminate()
    discard relay.waitForExit(5_000)
    relay.close()

  proc startHold(holderEnv: StringTableRef; name: string;
                 extra: seq[string]): Process =
    startProcess(cliPath(), env = holderEnv, args = @["vm", "hold",
      "--name", name, "--cpu-milli", "1000", "--memory-bytes", "64MiB",
      "--started-from-stdin"] & extra, options = {})

  proc granted(p: Process): bool =
    var line = ""
    if not p.outputStream.readLine(line): return false
    line.startsWith("granted ")

  proc endsWithin(p: Process; millis: int): int =
    ## The holder's exit status, or -1 if it still runs after `millis`.
    let deadline = epochTime() + millis.float / 1000.0
    while epochTime() < deadline:
      let code = p.peekExitCode()
      if code != -1: return code
      sleep(50)
    -1

  proc vmLeaseHeld(name: string): bool =
    ("vm " & name) in cli(env, ["leases", "--json"]).output

  proc daemonNamesProcess(pid: int): bool =
    ## Whether the daemon's status names `pid` as a VM's process.
    ("\"process_id\":" & $pid) in cli(env, ["status", "--json"]).output

  suite "runquota vm hold keeps a refused report's lease until the " &
      "process has exited":
    test "CONTROL: through the relay with nothing refused, it starts, and " &
        "releases with status 0 when the VM's process ends":
      let (relay, holderEnv) = startRelay("ctl", "")
      defer: stopRelay(relay)
      let vm = startProcess("sleep", args = ["60"], options = {poUsePath})
      defer: vm.close()
      let p = startHold(holderEnv, "vmok", @[])
      defer: p.close()
      require p.granted
      p.inputStream.write($vm.processID & "\n")
      p.inputStream.flush()
      var line = ""
      check p.outputStream.readLine(line) and line == "started"
      check vmLeaseHeld("vmok")
      vm.terminate()
      discard vm.waitForExit()
      check p.endsWithin(10_000) == 0
      check not vmLeaseHeld("vmok")

    test "(i) the first report refused: no 'started', the lease is kept " &
        "while the process runs, then released with status 1":
      let (relay, holderEnv) = startRelay("first", "1")
      defer: stopRelay(relay)
      let vm = startProcess("sleep", args = ["60"], options = {poUsePath})
      defer: vm.close()
      let p = startHold(holderEnv, "vmfirst", @[])
      defer: p.close()
      require p.granted
      p.inputStream.write($vm.processID & "\n")
      p.inputStream.flush()
      p.inputStream.close()
      # Held while the process it named runs, though the daemon was told
      # no process.
      check p.endsWithin(2_000) == -1
      check vmLeaseHeld("vmfirst")
      check not daemonNamesProcess(vm.processID)
      vm.terminate()
      discard vm.waitForExit()
      check p.endsWithin(10_000) == 1
      check not vmLeaseHeld("vmfirst")
      let said = p.errorStream.readAll()
      check "the relay refuses this report" in said
      check ("the VM's process " & $vm.processID & " could not be " &
        "reported; the lease is kept") in said
      # No 'started' on its output.
      check p.outputStream.readAll().strip() == ""

    test "(ii) a restart's report refused: the lease is kept while the new " &
        "process runs, then released with status 1":
      let (relay, holderEnv) = startRelay("restart", "2")
      defer: stopRelay(relay)
      let first = startProcess("sleep", args = ["60"], options = {poUsePath})
      defer: first.close()
      let second = startProcess("sleep", args = ["60"],
        options = {poUsePath})
      defer: second.close()
      let answer = root / "restart-answer"
      writeFile(answer, $second.processID & "\n")
      let p = startHold(holderEnv, "vmrestart", @["--restart-grace",
        $GraceSec, "--", "/bin/sh", "-c", "cat \"$1\"", "sh", answer])
      defer: p.close()
      require p.granted
      p.inputStream.write($first.processID & "\n")
      p.inputStream.flush()
      var line = ""
      check p.outputStream.readLine(line) and line == "started"
      p.inputStream.close()
      # The VM restarts in place: its first process ends, the probe names
      # the second, and that report is refused.
      first.terminate()
      discard first.waitForExit()
      check p.endsWithin((GraceSec + 2) * 1000) == -1
      check vmLeaseHeld("vmrestart")
      # The daemon still names the first process: the report was refused.
      check daemonNamesProcess(first.processID)
      check not daemonNamesProcess(second.processID)
      # The second process ends and the probe finds the VM gone.
      writeFile(answer, "")
      second.terminate()
      discard second.waitForExit()
      check p.endsWithin((GraceSec + 5) * 1000) == 1
      check not vmLeaseHeld("vmrestart")

  stopOwned(daemon)
  removeDir(root)
when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_vm_hold_keeps_a_refused_report", "Linux",
    "virtual machine registration (`runquota vm hold`) is implemented on Linux only")
