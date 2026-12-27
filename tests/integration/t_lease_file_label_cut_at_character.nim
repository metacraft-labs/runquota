## A lease's label crosses a daemon restart in the lease file, whose record
## holds as much of it as the room left after the charged fields and entries
## (the user book's "Running leases across a restart"). A longer label was
## cut at a byte count, so a multi-byte
## character across the limit left a recharged lease whose label is not
## UTF-8, and `runquota leases --json` of the next daemon was unreadable for
## strict readers. Pinned here over a real crash and restart:
##
## - a label with a multi-byte character across the limit is cut BEFORE
##   that character. Three labels of three-byte characters behind 0, 1 or
##   2 ASCII bytes put the limit inside a character for two of them,
##   whatever the room is. Fails if `layoutOf` cuts by bytes;
## - a file an OLDER daemon wrote, holding a label cut inside a character
##   and one that was never checked, is repaired on reading: the daemon
##   starts, recharges both leases and lists them as valid UTF-8, with
##   U+FFFD for each bad byte. Fails if the recharge copies the bytes as
##   they are. Control: a valid non-ASCII label is kept exactly.
##
## NO MOCKS: real daemons, a real SIGKILL, real children.

import ../support/reasoned_skip

when defined(posix):
  import std/[json, os, osproc, posix, strutils, unittest]

  from shm_lease/anchor import processStartTime
  import runquota_core/types
  import runquota_persistence/crash_recovery
  import daemon_restart_fixture
  import strict_utf8

  const
    ChildSeconds = 120
      ## Longer than the case: the test ends the children itself.
    Euro = "\xE2\x82\xAC"
    Replacement = "\xEF\xBF\xBD"

  proc oldRecord(id: uint64; pid: int; label: string; flags = 0'u32):
      LeaseRecord =
    LeaseRecord(leaseId: id, sessionId: 1, childPid: uint64(pid),
      childStartStamp: processStartTime(pid), cpuMilli: 500,
      memoryBytes: 1'u64 shl 20, ownerId: uint64(getuid()), ownerKind: 2,
      ioClass: ioNormal, purpose: leasePurposeWork,
      priority: priorityNormal, processCount: 1, machineId: "local",
      label: label, flags: flags, originRunId: 0x6161'u64,
      originLeaseId: id)

  proc rawLeases(scene: RestartScene): string =
    scene.runquota(["leases", "--json"]).output

  proc labelsWhere(scene: RestartScene; recharged: bool): seq[string] =
    for lease in scene.leasesJson(){"leases"}.getElems():
      if lease{"recharged"}.getBool() == recharged:
        result.add(lease{"label"}.getStr())

  suite "a lease label in the lease file":
    test "a label longer than a record is cut at a character boundary " &
        "across a restart (mutation: cut at the byte count)":
      var scene = newScene("rqlbc")
      defer: scene.cleanup()
      scene.startDaemon()
      # 0, 1 and 2 bytes of ASCII, then 1000 three-byte characters: longer
      # than any record holds, and wherever the room ends, it falls inside a
      # character for two of the three shifts.
      var labels: seq[string] = @[]
      for shift in 0 .. 2:
        labels.add(repeat('x', shift) & Euro.repeat(1000))
      var holders: seq[Process] = @[]
      var children: seq[int] = @[]
      defer:
        for holder in holders: killAndClose(holder)
        for child in children: discard endProcess(child)
      for shift, label in labels:
        let pidFile = scene.root / ("c" & $shift & ".pid")
        holders.add(scene.startRunquota(acquireArgs(label,
          pidWritingCommand(pidFile, ChildSeconds), cpuMilli = 500,
          memory = "64MiB")))
        prerequisite awaitFile(pidFile), "lease " & $shift &
          " never started its child"
        children.add(readPid(pidFile))
      # Each lease is recorded once the daemon shows it running.
      var running = 0
      for _ in 0 ..< 400:
        running = 0
        for lease in scene.leasesJson(){"leases"}.getElems():
          if lease{"state"}.getStr() == "running": inc running
        if running == labels.len: break
        sleep(25)
      prerequisite running == labels.len, "the leases never all ran: " &
        $scene.leasesJson()
      # CONTROL under the first daemon: the live labels are whole.
      let live = scene.labelsWhere(recharged = false)
      for label in labels:
        check label in live

      scene.crashDaemon()
      scene.startDaemon()
      let raw = scene.rawLeases()
      checkpoint "leases under the second daemon (" & $raw.len & " bytes)"
      # THE CLAUSE: the listing of the second daemon is valid UTF-8.
      check strictUtf8(raw)
      let recharged = scene.labelsWhere(recharged = true)
      check recharged.len == labels.len
      var shortened = 0
      for got in recharged:
        # The cut text is a prefix of exactly one label (their ASCII runs
        # differ in length). The reload repair must have had nothing to
        # repair: a cut inside a character would show here as U+FFFD.
        var source = ""
        for label in labels:
          if got.len > 3 and label.startsWith(got):
            source = label
        checkpoint "a recharged label of " & $got.len & " bytes"
        check Replacement notin got
        check source.len > 0
        if source.len > 0 and got.len < source.len:
          inc shortened
          # Cut where a character starts: the next byte is not one of its
          # continuation bytes.
          check (ord(source[got.len]) and 0xC0) != 0x80
      # Anti-vacuity: every label was longer than the record holds.
      check shortened == labels.len

    test "a label an older daemon cut inside a character, or never " &
        "checked, is repaired and the daemon starts (mutation: copy " &
        "the recorded bytes)":
      var scene = newScene("rqlbo")
      defer: scene.cleanup()
      let child = startProcess("sleep", args = [$ChildSeconds],
        options = {poUsePath})
      defer: killAndClose(child)
      let pid = child.processID
      createDir(scene.endpointDir)
      setFilePermissions(scene.endpointDir,
        {fpUserRead, fpUserWrite, fpUserExec})
      var file = createLeaseFile(scene.leaseFilePath, 0x6161'u64, [
        # As an older daemon cut it: inside the euro sign.
        oldRecord(1, pid, "old-" & Euro[0 .. 1], FlagLabelTruncated),
        # As an older daemon took it, before labels were checked.
        oldRecord(2, pid, "raw\xFFbytes"),
        oldRecord(3, pid, "kept-\xC3\xA9" & Euro)],
        slotCount = 16)
      prerequisite file.state == lfsOpen,
        "the hand-built lease file was not written: " & file.reason
      file.close()

      scene.startDaemon()
      let raw = scene.rawLeases()
      check strictUtf8(raw)
      let status =
        try: parseJson(scene.statusText())
        except CatchableError: newJObject()
      checkpoint "lease_file: " & $status{"lease_file"}
      check status{"lease_file"}{"state"}.getStr() == "open"
      let recharged = scene.labelsWhere(recharged = true)
      checkpoint "recharged labels: " & $recharged.len
      check recharged.len == 3
      check ("old-" & Replacement & Replacement) in recharged
      check ("raw" & Replacement & "bytes") in recharged
      # CONTROL: a valid label is not touched.
      check ("kept-\xC3\xA9" & Euro) in recharged
      # The record version the daemon writes back holds the repaired text,
      # so a second restart reads it unchanged.
      scene.crashDaemon()
      scene.startDaemon()
      check strictUtf8(scene.rawLeases())
      check ("raw" & Replacement & "bytes") in
        scene.labelsWhere(recharged = true)
else:
  platformUnavailable(
    "t_lease_file_label_cut_at_character", "POSIX",
    "the scene crashes a POSIX daemon and owns POSIX children")
