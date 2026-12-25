## `runquota vm hold` asks its probe when its provider ends before reporting
## the VM.
##
## A provider (a VM manager) starts `runquota vm hold --started-from-stdin`,
## waits for `granted`, starts the VM, and then writes the VM's process on
## the holder's stdin. A provider that ends between the start and that line
## (killed, or crashed) closes the holder's stdin. The holder used to take
## that as "no VM was started" and release, while the VM it had been granted
## for was booting: a running VM, counted by nobody. With `--restart-grace`
## the holder has a probe that tells a running VM from a stopped or a gone
## one, and it now asks it first: a running process is held, as after a
## restart in place; gone, or not running when the grace ends, releases.
## Without a probe it releases at once, as before.
##
## The holder detaches its streams before it asks the probe, so a release
## that follows can be told only by the daemon: its output names each VM
## a holder released, with the process it reported. The last suite reads
## that output once the daemon has stopped.
##
## NO MOCKS of RunQuota. The shipped CLI and a real private `runquotad` on a
## scratch socket (`private_daemon_fixture`). The probe is a `/bin/sh`
## script printing what a scratch file says, and the "VM" is a real child
## process (`sleep`) of this test. ONE STAND-IN: the daemon reads its memory
## figures from a scratch `/proc` (`RUNQUOTA_PROC_ROOT`, honoured only in the
## private endpoint scope), so whether the VM's memory is granted does not
## depend on how much memory the host running the test has free.

when defined(linux):
  import std/[os, osproc, posix, streams, strtabs, strutils, times, unittest]

  import daemon_binary
  import private_daemon_fixture

  const
    KiB = 1024'u64
    GiB = 1024'u64 * 1024'u64 * 1024'u64
    GraceSec = 3

  let root = scratchDir("rqvmholdeof")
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

  var runningVmPid = 0

  proc probeArgs(answer: string): seq[string] =
    ## The probe prints the file `answer`: a pid (running), `0` (stopped),
    ## or nothing (gone), as a VM manager's probe does.
    @["--restart-grace", $GraceSec, "--", "/bin/sh", "-c", "cat \"$1\"",
      "sh", answer]

  proc startHold(name: string; extra: seq[string]): Process =
    startProcess(cliPath(), env = env, args = @["vm", "hold", "--name", name,
      "--cpu-milli", "1000", "--memory-bytes", "64MiB",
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

  proc leasesText(): string = cli(env, ["leases", "--json"]).output
  proc statusText(): string = cli(env, ["status", "--json"]).output

  proc vmLeaseHeld(name: string): bool = ("vm " & name) in leasesText()

  suite "runquota vm hold, its provider ended before reporting the VM":
    test "CONTROL: without a probe, it releases at once":
      let p = startHold("vmctl", @[])
      defer: p.close()
      require p.granted
      check vmLeaseHeld("vmctl")
      p.inputStream.close()
      check p.endsWithin(5000) == 0
      check "no VM was started; released" in p.errorStream.readAll()
      check not vmLeaseHeld("vmctl")

    test "the probe reports the VM's running process: it is held, and " &
        "released when that process ends":
      let vm = startProcess("sleep", args = ["60"], options = {poUsePath})
      defer: vm.close()
      runningVmPid = vm.processID
      let answer = root / "running-answer"
      writeFile(answer, $vm.processID & "\n")
      let p = startHold("vmrun", probeArgs(answer))
      defer: p.close()
      require p.granted
      p.inputStream.close()
      # Held, now with the VM's process: the daemon watches it.
      var watched = false
      for _ in 0 ..< 100:
        if ("\"process_id\":" & $vm.processID) in statusText():
          watched = true
          break
        sleep(50)
      check watched
      check p.endsWithin(GraceSec * 1000 + 1000) == -1
      check vmLeaseHeld("vmrun")
      # The VM ends and its manager forgets it: gone, so the holder releases.
      writeFile(answer, "")
      vm.terminate()
      discard vm.waitForExit()
      check p.endsWithin(10_000) == 0
      check not vmLeaseHeld("vmrun")

    test "the provider gone with the holder's stderr reader: it still " &
        "asks the probe and holds the running VM":
      # A provider that dies takes the read end of the holder's stderr pipe
      # with it. The holder then writes to a pipe nobody reads (EPIPE); that
      # must not end it before it asks the probe.
      let vm = startProcess("sleep", args = ["60"], options = {poUsePath})
      defer: vm.close()
      let answer = root / "noreader-answer"
      writeFile(answer, $vm.processID & "\n")
      # This probe also records the signals it was started with ignored.
      let ignored = root / "noreader-sigign"
      let p = startHold("vmnoreader", @["--restart-grace", $GraceSec, "--",
        "/bin/sh", "-c", "grep '^SigIgn:' /proc/$$/status > \"$2\"; " &
        "cat \"$1\"", "sh", answer, ignored])
      defer: p.close()
      require p.granted
      p.errorStream.close()
      p.inputStream.close()
      var watched = false
      for _ in 0 ..< 100:
        if ("\"process_id\":" & $vm.processID) in statusText():
          watched = true
          break
        sleep(50)
      check watched
      check p.endsWithin(GraceSec * 1000 + 1000) == -1
      check vmLeaseHeld("vmnoreader")
      # The holder ignores SIGPIPE; the probe it starts does not.
      let sigIgn =
        if fileExists(ignored): readFile(ignored).splitWhitespace() else: @[]
      checkpoint("the probe's SigIgn: " & $sigIgn)
      check sigIgn.len == 2
      if sigIgn.len == 2:
        check (fromHex[uint64](sigIgn[1]) and (1'u64 shl (SIGPIPE - 1))) ==
          0'u64
      writeFile(answer, "")
      vm.terminate()
      discard vm.waitForExit()
      check p.endsWithin(10_000) == 0
      check not vmLeaseHeld("vmnoreader")

    test "the probe reports the VM gone: it releases":
      let answer = root / "gone-answer"
      writeFile(answer, "")
      let p = startHold("vmgone", probeArgs(answer))
      defer: p.close()
      require p.granted
      p.inputStream.close()
      check p.endsWithin(5000) == 0
      check not vmLeaseHeld("vmgone")

    test "the probe reports the VM defined but not running: it releases " &
        "when the grace ends":
      let answer = root / "stopped-answer"
      writeFile(answer, "0\n")
      let p = startHold("vmstop", probeArgs(answer))
      defer: p.close()
      require p.granted
      let closedAt = epochTime()
      p.inputStream.close()
      check p.endsWithin(GraceSec * 1000 + 5000) == 0
      check epochTime() - closedAt >= float(GraceSec) - 0.5
      check not vmLeaseHeld("vmstop")

  # The daemon's output, read before `stopOwned`, which closes its streams:
  # ended politely first, so all it wrote is there.
  if daemon.running:
    daemon.terminate()
    discard daemon.waitForExit(10_000)
  let daemonOutput = daemon.output
  stopOwned(daemon)

  suite "the daemon names each VM its holder released":
    test "the probe's VM with the process it reported; the others with " &
        "none reported":
      let lines = daemonOutput.splitLines()
      proc releaseOf(name: string): string =
        for line in lines:
          if line.startsWith("runquotad: virtual machine " & name &
              " (lease "):
            return line
      for name in ["vmctl", "vmgone", "vmstop"]:
        checkpoint name
        check releaseOf(name).endsWith(
          ") released by its holder; no process was reported")
      check runningVmPid != 0
      check releaseOf("vmrun").endsWith(
        ") released by its holder; its last reported process was " &
        $runningVmPid)

  removeDir(root)

when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_vm_hold_asks_its_probe_when_the_provider_ends", "Linux",
    "virtual machine registration (`runquota vm hold`) is implemented on Linux only")
