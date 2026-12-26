## Under `RUNQUOTA_STRICT`, a memory cap in kill mode whose grant carries no
## kill figure is refused, and its fallback to advisory is said either way.
##
## A `learned` or `declared` cap is only a warning threshold in kill mode;
## the grant's kill figure (or, from an older daemon, the memory budget) is
## what the launcher enforces (`killFigureBytes`). A grant with neither
## leaves nothing to enforce: the launcher turns the cap advisory. That
## used to be silent. Now `runquota run` says it on stderr every time
## ("memory cap falls back to advisory: ..."), names the daemon's protocol
## minor when the daemon is older than the kill figure, and under STRICT
## refuses the run before it starts: exit 1, the command never ran, the
## lease given back.
##
## THE GRANT WITHOUT THE FIGURES IS PLANTED BY A RELAY. This binary, in a
## role (`RelayRole`), listens on a socket of its own and passes every RQSP
## frame between the client and a real private `runquotad` unchanged,
## except a grant (`LeaseGranted`, or a granted decision in a
## `LeaseDecisionBatch`): with "strip" it clears the cap block's kill
## figure and memory budget, as a daemon older than the kill figure sends
## them. A current daemon always sends both for a declared cap, and no
## older daemon is built here. The older daemon's protocol minor is the
## client library's test knob (`RUNQUOTA_TEST_DAEMON_MINOR`). The grant's
## basis is real: a growth declaration (`expect-growth --to`) larger than
## the daemon's whole budget makes the daemon grant a `declared` cap.
##
## CONTROLS, every one through the relay: with nothing stripped the same
## STRICT run starts (its cap has a kill figure); with the figures stripped
## but the cap advisory by choice (`RUNQUOTA_MEMORY_CAP=advisory`), or no
## cap at all (`none`), STRICT runs it and nothing falls back. The suite's
## launches are not placed (`RUNQUOTA_CGROUP_ROOT=off`): a tree that is not
## placed is not this check's, and the control with the kill figure shows
## that it is not refused for that.

when defined(linux):
  import std/[net, os, osproc, posix, streams, strtabs, strutils, unittest]

  import runquota_core
  import runquota_ipc
  import runquota_protocol
  from runquota_client import StrictRefusalExitCode
  import daemon_binary
  import private_daemon_fixture

  const
    KiB = 1024'u64
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    RelayRole = "RUNQUOTA_TEST_GRANT_RELAY"
      ## This binary as the relay: "<relay socket>\n<daemon socket>\n<mode>",
      ## mode "strip" or "pass".
    Key = "strict-cap-key"

  if existsEnv(RelayRole):
    let parts = getEnv(RelayRole).split('\n')
    let relayPath = parts[0]
    let daemonPath = parts[1]
    let strip = parts[2] == "strip"
    var listener = bindEndpoint(unixEndpoint(relayPath))
    writeFile(relayPath & ".ready", "")
    while true:
      var client = acceptConnection(listener)
      var upstream = connectEndpoint(unixEndpoint(daemonPath))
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
            if upstream.writeFrame(encodeFrame(frame.header.messageKind,
                frame.header.flags, frame.header.requestId, frame.payload),
                diag, 5_000) != frameWritten:
              break serving
          if fromDaemon:
            var frame: RqspFrame
            if not upstream.receiveFrame(frame, diag, 5_000): break serving
            var payload = frame.payload
            if strip and frame.header.messageKind == rqLeaseGranted:
              var granted: LeaseGrantedMessage
              if decodeLeaseGranted(payload, granted) and
                  granted.memoryCap.known:
                granted.memoryCap.killBytes = 0'u64
                granted.memoryCap.budgetBytes = 0'u64
                payload = encodeLeaseGranted(granted)
            elif strip and frame.header.messageKind == rqLeaseDecisionBatch:
              # `run` offers a candidate: its grant comes in a batch.
              var batch: LeaseDecisionBatchMessage
              if decodeLeaseDecisionBatch(payload, batch):
                for decision in batch.decisions.mitems:
                  if decision.memoryCap.known:
                    decision.memoryCap.killBytes = 0'u64
                    decision.memoryCap.budgetBytes = 0'u64
                payload = encodeLeaseDecisionBatch(batch)
            if client.writeFrame(encodeFrame(frame.header.messageKind,
                frame.header.flags, frame.header.requestId, payload),
                diag, 5_000) != frameWritten:
              break serving
      client.close()
      upstream.close()

  let root = scratchDir("rqstrictcap")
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

  proc startRelay(name, mode: string): (Process, string) =
    let relaySocket = root / (name & ".sock")
    var relayEnv = newStringTable(modeCaseSensitive)
    for key, value in env.pairs: relayEnv[key] = value
    relayEnv[RelayRole] = relaySocket & "\n" & socket & "\n" & mode
    let relay = startProcess(getAppFilename(), env = relayEnv,
      options = {poParentStreams})
    var waited = 0
    while not fileExists(relaySocket & ".ready") and waited < 10_000:
      sleep(20)
      waited += 20
    (relay, relaySocket)

  proc stopRelay(relay: Process) =
    relay.terminate()
    discard relay.waitForExit(5_000)
    relay.close()

  type Ran = object
    code: int
    stderrText: string
    commandRan: bool

  proc runThrough(relaySocket, name, capMode: string; strict: bool;
                  daemonMinor = ""): Ran =
    ## `runquota run` through the relay, its command touching a marker.
    let marker = root / (name & ".ran")
    var runEnv = newStringTable(modeCaseSensitive)
    for key, value in env.pairs: runEnv[key] = value
    runEnv["RUNQUOTA_SOCKET"] = relaySocket
    runEnv["RUNQUOTA_MEMORY_CAP"] = capMode
    if strict: runEnv["RUNQUOTA_STRICT"] = "1"
    else: runEnv.del("RUNQUOTA_STRICT")
    if daemonMinor.len > 0: runEnv["RUNQUOTA_TEST_DAEMON_MINOR"] = daemonMinor
    let p = startProcess(cliPath(), env = runEnv, args = @["run",
      "--verbose", "--width", "1", "--mem", "64M", "--stats-key", Key, "--",
      "touch", marker], options = {poUsePath})
    defer: p.close()
    result.stderrText = p.errorStream.readAll()
    result.code = p.waitForExit()
    result.commandRan = fileExists(marker)
    checkpoint name & ": exit " & $result.code & "; stderr:\n" &
      result.stderrText

  proc noLeaseLeft(): bool =
    "\"leases\":[]" in cli(env, ["leases", "--json"]).output.replace(" ", "")

  let declaredGrant = cli(env, ["expect-growth", Key, "--to", "64G"])
  prerequisite(declaredGrant.code == 0, "expect-growth: " &
      declaredGrant.output)

  suite "STRICT refuses a kill-mode memory cap whose grant has no kill figure":
    test "CONTROL: the figures passed on, a STRICT kill-mode run starts":
      let (relay, relaySocket) = startRelay("pass", "pass")
      defer: stopRelay(relay)
      let ran = runThrough(relaySocket, "pass", "kill", strict = true)
      check ran.code == 0
      check ran.commandRan
      # The precondition of every case here: the grant's cap is declared,
      # and with its figures passed on it warns, and kills at the figure.
      check "warns past" in ran.stderrText
      check "falls back to advisory" notin ran.stderrText
      check "memory cap cannot be enforced" notin ran.stderrText

    test "STRICT, the figures stripped: refused, the command never ran, " &
        "no lease left; what the grant lacks is named, no minor":
      let (relay, relaySocket) = startRelay("stripstrict", "strip")
      defer: stopRelay(relay)
      let ran = runThrough(relaySocket, "stripstrict", "kill", strict = true)
      check ran.code == StrictRefusalExitCode
      check not ran.commandRan
      check noLeaseLeft()
      check "memory cap falls back to advisory: the grant's declared cap" in
        ran.stderrText
      check "no kill figure and no memory budget" in ran.stderrText
      check "RUNQUOTA_STRICT is set and the memory cap cannot be enforced" in
        ran.stderrText
      check "protocol minor" notin ran.stderrText

    test "STRICT, from a daemon older than the kill figure: refused, and " &
        "its protocol minor is named":
      let (relay, relaySocket) = startRelay("old", "strip")
      defer: stopRelay(relay)
      let ran = runThrough(relaySocket, "old", "kill", strict = true,
        daemonMinor = $(WarnFirstMinor - 1'u16))
      check ran.code == StrictRefusalExitCode
      check not ran.commandRan
      check noLeaseLeft()
      check ("the daemon speaks protocol minor " & $(WarnFirstMinor - 1'u16) &
        ", older than the kill figure (minor " & $WarnFirstMinor & ")") in
        ran.stderrText

    test "without STRICT, the figures stripped: it runs, and the fallback " &
        "is said":
      let (relay, relaySocket) = startRelay("stripplain", "strip")
      defer: stopRelay(relay)
      let ran = runThrough(relaySocket, "stripplain", "kill", strict = false)
      check ran.code == 0
      check ran.commandRan
      check "memory cap falls back to advisory: the grant's declared cap" in
        ran.stderrText
      check "memory cap cannot be enforced" notin ran.stderrText

    test "CONTROL: STRICT with the cap advisory by choice, or none, runs; " &
        "nothing falls back":
      let (relay, relaySocket) = startRelay("ctl", "strip")
      defer: stopRelay(relay)
      for mode in ["advisory", "none"]:
        let ran = runThrough(relaySocket, "ctl-" & mode, mode, strict = true)
        check ran.code == 0
        check ran.commandRan
        check "falls back to advisory" notin ran.stderrText
        check "memory cap cannot be enforced" notin ran.stderrText

  daemon.terminate()
  discard daemon.waitForExit()
  daemon.stopOwned()
else:
  import reasoned_skip
  platformUnavailable("t_strict_refuses_a_memory_cap_without_its_kill_figure",
    "Linux", "the kill-figure relay uses Linux poll on the RQSP sockets")
