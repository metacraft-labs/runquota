## Trap 2 in `runquota status`: the systemd unit enclosing the cgroup root
## must keep `Delegate=yes` and must not set `OOMPolicy=stop` or `kill`, or
## one task's cap kill could stop the whole unit.
##
## WHAT IS GUARDED, each with the change that makes it fail:
##
## * The unit is the deepest `.service` / `.scope` strictly above the root,
##   with the user manager's units told apart from the system manager's.
##   Mutation: taking the first unit from the top (an explicit root under a
##   unit of the user's manager then names `user@<uid>.service`).
## * Unsafe when `Delegate` is not `yes`, when `OOMPolicy` is `stop` or
##   `kill`, and when either is unknown. Mutation: ignoring `OOMPolicy`
##   (the `Delegate=yes OOMPolicy=stop` case then reads as safe).
## * Every unit above the root is checked, deepest first, up to and
##   including `user@<uid>.service`: any one with a bad policy can be
##   stopped by a cap kill below it. Mutation: the nearest unit only.
## * A `systemctl` that does not answer is killed at the timeout (a
##   stand-in program in its place, the one non-real part, because a hung
##   bus cannot be arranged). Mutation: waiting without a timeout.
## * On this host, the real `systemctl show` of the unit enclosing the
##   default root answers (when there is a systemd user manager to ask).
## * Each unit carries its own cgroup directory. Mutation: the root's path
##   (the launch-time record would then land on the root, not the unit).
## * The launch-time verdict record (`unitSafetyRecordText`,
##   `parseUnitSafetyRecord`): safe and unsafe round-trip with the reason; a
##   record older than `UnitSafetyRecordSeconds`, from the future, or not a
##   record at all is not trusted. Mutation: no age check (a reloaded unit's
##   new `OOMPolicy=stop` would then never be seen by a launch).
## * `unitsUnsafeReason` names the first unsafe unit, and no unit at all is
##   unsafe. Mutation: no units reading as safe.
## * On this host, `memoryCapUnitUnsafeAtLaunch` agrees with the full query
##   (the record cleared first, so a stale one cannot answer for it),
##   records its verdict on the nearest unit, and a NEW process reads that
##   record instead of asking: it is given a `systemctl` that always fails
##   and still answers what the record says. Mutation: skipping the record
##   (the child then answers with the failing systemctl's error).
## * A `systemctl` other than the real one is neither recorded nor
##   remembered. Mutation: recording it (the real unit then carries a
##   forged verdict for ten minutes, the hazard an earlier form of this
##   test had).
## * The fallback record in the user's runtime directory, for a unit whose
##   cgroup cannot carry one: round-trips, and is not trusted for a new
##   cgroup at the same path (another inode, a restarted unit). Mutation:
##   no inode check.
## * The reason reads the same from the asking launch and from a record
##   (`recordedReason`). Mutation: returning the uncut reason.
##
## NO MOCKS: the pure rules take `systemctl show` text; the host case runs
## the real `systemctl`.
import std/[os, osproc, posix, streams, strtabs, strutils, times, unittest]
import runquota_process/memory_cap_unit
when defined(linux):
  import runquota_process/cgroup_placement

const RecordReaderEnvVar = "RUNQUOTA_TEST_UNIT_RECORD_READER"
  ## Set only in the child launched by the record test below: it asks for
  ## the launch-time verdict of the root named in the variable with a
  ## `systemctl` that always fails, prints the answer and exits.

if getEnv(RecordReaderEnvVar).len > 0:
  stdout.write("verdict=" & memoryCapUnitUnsafeAtLaunch(
    getEnv(RecordReaderEnvVar), systemctl = "/bin/false"))
  quit(0)

const SlowSystemctlEnvVar = "RUNQUOTA_TEST_SLOW_SYSTEMCTL"
  ## Set only in the child `queryUnitPolicy` launches below, on Windows,
  ## where there is no shebang script to stand in for a hung `systemctl`
  ## (`startProcess` there has no shell to interpret one, and a bare
  ## extensionless file is "not a valid Win32 application"). This test
  ## binary, re-invoked, sleeps past the timeout in its place.

if getEnv(SlowSystemctlEnvVar).len > 0:
  sleep(30_000)
  quit(0)

suite "the unit enclosing the cgroup root":
  test "the deepest service or scope above the root":
    let default = enclosingUnit(
      "/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/runquota.slice")
    check default.name == "user@1000.service"
    check not default.userManager
    let explicit = enclosingUnit("/sys/fs/cgroup/user.slice/user-1000.slice/" &
      "user@1000.service/app.slice/build.service/rq")
    check explicit.name == "build.service"
    check explicit.userManager
    let scope = enclosingUnit("/sys/fs/cgroup/user.slice/user-1000.slice/" &
      "user@1000.service/app.slice/x.scope/rq.slice")
    check scope.name == "x.scope"
    # The root itself is never its own enclosing unit.
    check enclosingUnit("/sys/fs/cgroup/system.slice/a.service").name == ""
    check enclosingUnit("/sys/fs/cgroup/a.slice/b.slice").name == ""
    check enclosingUnit("").name == ""

  test "every unit above the root, deepest first, up to the user manager":
    let units = enclosingUnits("/sys/fs/cgroup/user.slice/user-1000.slice/" &
      "user@1000.service/app.slice/build.service/inner.scope/rq")
    check units.len == 3
    check units[0].name == "inner.scope" and units[0].userManager
    check units[1].name == "build.service" and units[1].userManager
    check units[2].name == "user@1000.service" and not units[2].userManager
    check enclosingUnits("/sys/fs/cgroup/user.slice/user-1000.slice/" &
      "user@1000.service/runquota.slice").len == 1

  test "each unit carries its own cgroup directory":
    let units = enclosingUnits("/sys/fs/cgroup/user.slice/user-1000.slice/" &
      "user@1000.service/app.slice/build.service/rq")
    check units[0].dir == "/sys/fs/cgroup/user.slice/user-1000.slice/" &
      "user@1000.service/app.slice/build.service"
    check units[1].dir ==
      "/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service"
    check enclosingUnit("/sys/fs/cgroup/user.slice/user-1000.slice/" &
      "user@1000.service/runquota.slice").dir ==
      "/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service"

  test "the launch-time verdict record: fresh records only":
    var unsafe = "unset"
    let now = 1_800_000_000'i64
    check parseUnitSafetyRecord(unitSafetyRecordText("", now), now, unsafe)
    check unsafe == ""
    let why = "user@1000.service: OOMPolicy=stop (must not be stop or kill)"
    let text = unitSafetyRecordText(why, now)
    check text.len <= 64
    check parseUnitSafetyRecord(text, now + 5, unsafe)
    check unsafe.len > 0 and why.startsWith(unsafe)
    # Aged out, from the future, or not a record: not trusted.
    check not parseUnitSafetyRecord(unitSafetyRecordText("", now),
      now + UnitSafetyRecordSeconds + 1, unsafe)
    check parseUnitSafetyRecord(unitSafetyRecordText("", now),
      now + UnitSafetyRecordSeconds, unsafe)
    check not parseUnitSafetyRecord(unitSafetyRecordText("", now + 10), now,
      unsafe)
    for junk in ["", "safe", "safe@", "safe@x", "yes", "unsafe@12x:a"]:
      checkpoint(junk)
      check not parseUnitSafetyRecord(junk, now, unsafe)

  test "a reason reads the same whether asked or read from a record":
    let long = "user@1000.service: Delegate=no (must be yes), OOMPolicy=" &
      "stop (must not be stop or kill)"
    let cut = recordedReason(long)
    check cut.len > 0 and cut.len < long.len and long.startsWith(cut)
    # The cut does not depend on the timestamp's width: a one-digit stamp,
    # a real one, and the widest all read back the same reason, and the
    # record always fits. Mutation: cutting the whole record to its bound.
    for stamp in [7'i64, 1_795_949_670'i64, high(int64) - 1]:
      checkpoint($stamp)
      var back = ""
      let text = unitSafetyRecordText(long, stamp)
      check text.len <= 64
      check parseUnitSafetyRecord(text, stamp, back)
      check back == cut
    check recordedReason("") == ""
    check recordedReason("short") == "short"

  test "the first unsafe unit is named, and no unit is unsafe":
    let units = @[EnclosingUnit(name: "inner.scope"),
      EnclosingUnit(name: "user@1000.service")]
    let safe = parseUnitPolicy("Delegate=yes\nOOMPolicy=continue\n")
    let stop = parseUnitPolicy("Delegate=yes\nOOMPolicy=stop\n")
    check unitsUnsafeReason(units, [safe, safe]) == ""
    let why = unitsUnsafeReason(units, [safe, stop])
    check why.startsWith("user@1000.service: ")
    check "OOMPolicy=stop" in why
    check unitsUnsafeReason([], []).len > 0

  test "a systemctl that does not answer is stopped at the timeout":
    # A stand-in for a hung bus: a program in systemctl's place that does
    # not answer. The query must give up at its timeout, kill it, and say
    # so, rather than wait. Mutation: a wait without a real timeout.
    let dir = getTempDir() / ("rq-unit-" & $getpid())
    createDir(dir)
    defer: removeDir(dir)
    var slow: string
    when defined(windows):
      # No shebang script here: `startProcess` has no shell to run one
      # through, and an extensionless file is not a launchable program.
      # This test binary, re-invoked with the marker set, sleeps instead.
      slow = getAppFilename()
      putEnv(SlowSystemctlEnvVar, "1")
    else:
      slow = dir / "systemctl"
      # Absolute: systemctl runs with an environment that has no PATH.
      writeFile(slow, "#!/bin/sh\n" & findExe("sleep", followSymlinks = false) &
        " 30\n")
      setFilePermissions(slow, {fpUserRead, fpUserWrite, fpUserExec})
    defer:
      when defined(windows):
        delEnv(SlowSystemctlEnvVar)
    let started = epochTime()
    let policy = queryUnitPolicy(EnclosingUnit(name: "x.service"),
      timeoutMillis = 300, systemctl = slow)
    check not policy.known
    check "did not answer" in policy.problem
    check epochTime() - started < 5.0

  test "unsafe unless Delegate=yes and OOMPolicy is not stop or kill":
    check memoryCapUnsafeReason(parseUnitPolicy(
      "Delegate=yes\nOOMPolicy=continue\n")) == ""
    let stop = memoryCapUnsafeReason(parseUnitPolicy(
      "Delegate=yes\nOOMPolicy=stop\n"))
    check "OOMPolicy=stop" in stop
    check "OOMPolicy=kill" in memoryCapUnsafeReason(parseUnitPolicy(
      "OOMPolicy=kill\nDelegate=yes\n"))
    check "Delegate=no" in memoryCapUnsafeReason(parseUnitPolicy(
      "Delegate=no\nOOMPolicy=continue\n"))
    let unknown = parseUnitPolicy("Delegate=yes\n")
    check not unknown.known
    check memoryCapUnsafeReason(unknown).len > 0

  test "the status lines":
    let unit = EnclosingUnit(name: "user@1000.service")
    let safe = unitPolicyLines(unit, parseUnitPolicy(
      "Delegate=yes\nOOMPolicy=continue\n"))
    check safe == @["memory_cap_unit: user@1000.service delegate=yes " &
      "oom_policy=continue"]
    let unsafe = unitPolicyLines(unit, parseUnitPolicy(
      "Delegate=no\nOOMPolicy=stop\n"))
    check unsafe.len == 2
    check unsafe[1].startsWith("memory_cap_unsafe: ")
    check "user@1000.service" in unsafe[1]

  when defined(posix):
    test "this host's user manager answers":
      # `user@<uid>.service` is a systemd unit, which exists only on
      # Linux; `getuid()` itself has no Windows form (there is no uid
      # there, see runquota_core/owner_id.nim), unlike the runtime
      # "systemctl absent" case just below, which would run fine on any
      # POSIX host without one.
      let unit = EnclosingUnit(name: "user@" & $getuid() & ".service")
      let policy = queryUnitPolicy(unit)
      if not policy.known and findExe("systemctl").len == 0:
        echo "SKIPPED: " & policy.problem
        skip()
      elif not policy.known:
        # A container or CI host without a running user manager: say what
        # systemctl answered rather than fail on the host.
        echo "SKIPPED: " & policy.problem
        skip()
      else:
        check policy.delegate.len > 0
        check policy.oomPolicy.len > 0
        echo "  ", unitPolicyLines(unit, policy).join(" / ")

  when defined(linux):
    test "the launch-time verdict is recorded and read by the next launcher":
      # The default root's units on this host (the real user manager). The
      # verdict recorded is the real one, the same any launch writes.
      let unitDir = "/sys/fs/cgroup/user.slice/user-" & $getuid() &
        ".slice/user@" & $getuid() & ".service"
      let root = unitDir & "/runquota.slice"
      let units = enclosingUnits(root)
      var policies: seq[UnitPolicy]
      for unit in units:
        policies.add(queryUnitPolicy(unit))
      if not dirExists(unitDir) or policies.len == 0 or
          not policies[0].known:
        echo "SKIPPED: no systemd user manager to ask on this host"
        skip()
      else:
        let full = recordedReason(unitsUnsafeReason(units, policies))
        # Start from no record: a stale one would answer instead of asking.
        discard writeCgroupRecord(unitDir, UnitSafetyRecordAttr, "cleared")
        check memoryCapUnitUnsafeAtLaunch(root) == full
        var recorded = ""
        let fresh = parseUnitSafetyRecord(readCgroupRecord(unitDir,
          UnitSafetyRecordAttr), int64(epochTime()), recorded)
        if not fresh:
          # The record could not be written (no user xattrs on this
          # cgroupfs): a launch then asks once per process.
          echo "SKIPPED: no verdict record on " & unitDir
          skip()
        else:
          check recorded == full
          # A new process with a systemctl that always fails answers what
          # the record says, without asking; it may not record, so even a
          # mutation that skips the read leaves no false verdict behind.
          let child = startProcess(getAppFilename(),
            env = newStringTable({RecordReaderEnvVar: root}),
            options = {poStdErrToStdOut})
          let output = child.outputStream.readAll()
          check child.waitForExit() == 0
          child.close()
          check output == "verdict=" & full

  when defined(linux):
    test "the fallback record: round trip, and not for a new cgroup":
      let base = getTempDir() / ("rq-unit-file-" & $getpid())
      let runtime = base / "runtime"
      let unitDir = base / "user@1000.service"
      createDir(runtime)
      setFilePermissions(runtime, {fpUserRead, fpUserWrite, fpUserExec})
      createDir(unitDir)
      defer: removeDir(base)
      check readUnitSafetyFile(runtime, unitDir) == ""
      check writeUnitSafetyFile(runtime, unitDir, "safe@123")
      check readUnitSafetyFile(runtime, unitDir) == "safe@123"
      # The same path, a new directory (the old one moved aside, so the
      # inode cannot be reused): the record is not trusted.
      moveDir(unitDir, base / "old")
      createDir(unitDir)
      check readUnitSafetyFile(runtime, unitDir) == ""
      check readUnitSafetyFile("", unitDir) == ""
      check not writeUnitSafetyFile("", unitDir, "safe@1")

    test "a stand-in systemctl is neither recorded nor remembered":
      let unitDir = "/sys/fs/cgroup/user.slice/user-" & $getuid() &
        ".slice/user@" & $getuid() & ".service"
      let root = unitDir & "/rq-unit-standin.slice"
      if not dirExists(unitDir) or writeCgroupRecord(unitDir,
          UnitSafetyRecordAttr, "cleared").len > 0:
        echo "SKIPPED: no writable record on " & unitDir
        skip()
      else:
        let forged = memoryCapUnitUnsafeAtLaunch(root, systemctl = "/bin/false")
        check forged.len > 0
        check readCgroupRecord(unitDir, UnitSafetyRecordAttr) == "cleared"
        check readUnitSafetyFile(userRuntimeDir(), unitDir) == "" or
          not readUnitSafetyFile(userRuntimeDir(), unitDir).contains(forged)
        # A stand-in that answers with an unsafe policy whose reason is
        # longer than a record: the launch gives the reason as a record
        # would carry it, and still records nothing.
        let script = getTempDir() / ("rq-unit-unsafe-" & $getpid())
        writeFile(script, "#!/bin/sh\necho Delegate=no\necho OOMPolicy=stop\n")
        setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
        let long = memoryCapUnitUnsafeAtLaunch(root, systemctl = script)
        removeFile(script)
        let expected = recordedReason(unitsUnsafeReason(enclosingUnits(root),
          [parseUnitPolicy("Delegate=no\nOOMPolicy=stop\n")]))
        check expected.len > 0
        check long == expected
        check readCgroupRecord(unitDir, UnitSafetyRecordAttr) == "cleared"
        # The real answer is asked for, not the stand-in's remembered.
        let policy = queryUnitPolicy(EnclosingUnit(name: "user@" & $getuid() &
          ".service"))
        if policy.known:
          check memoryCapUnitUnsafeAtLaunch(root) ==
            recordedReason(unitsUnsafeReason(enclosingUnits(root), [policy]))
