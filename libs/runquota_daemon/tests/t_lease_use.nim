## `runquota pressure`'s `lease_use`: what each running lease uses of what it
## holds, in one word.
##
## WHY THE WORDS MATTER: somebody may end a job because the report calls it
## idle. So each word has a case with the figures that give it, and the cases
## that must NOT be idle are here too: a small tree that may wait for work done
## elsewhere, work outside the lease's cgroup, a lease without one, a figure
## that cannot be read or that fell, a frozen and a stopped tree.
##
## WHAT IS GUARDED, each with the change that turns it red:
## * a frozen or stopped tree is called so before its CPU time is judged;
## * work outside the lease's cgroup, or a lease without one, is never idle:
##   `whole` ignored, or taken from the last reading alone;
## * the bounds: 1 % of a CPU, one minute, five minutes, 128 MiB without page
##   cache;
## * an unreadable figure is `unknown`: reading it as 0;
## * a CPU total that fell is not "none used", also when it rises again;
## * another grant, process or cgroup starts a new window;
## * a stranger with the child's old number is not read;
## * a nested lease is its parent's, also one that ended between two readings;
## * a client in another pid namespace;
## * admission decides the same with the report asked for and the measurement
##   on: any rule that read these figures.
##
## STAND-INS: process trees and cgroups are read from a scratch directory laid
## out as `/proc` and as a cgroup folder (`RUNQUOTA_PROC_ROOT`, the daemon's own
## test hook in the private endpoint scope). A frozen cgroup needs rights a test
## has not, and ten minutes of idling is no test. The formats are the kernel's:
## https://docs.kernel.org/admin-guide/cgroup-v2.html
## https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html

import std/[json, locks, options, os, posix, strutils, tables, unittest]

import runquota_client/pressure_text
import runquota_core
import runquota_core/measurement
import runquota_daemon {.all.}
import runquota_daemon/child_identity
import runquota_daemon/host_administrator
import runquota_daemon/lease_use
import runquota_ipc
import runquota_protocol

import ../../../tests/support/pinned_cpu_pressure

const
  MiB = 1024'u64 * 1024'u64
  GiB = 1024'u64 * MiB
  Minute = 60_000'i64

when defined(linux):
  let ticksPerSecond = uint64(sysconf(SC_CLK_TCK))
  let root = getTempDir() / ("rq-lease-use-" & $getCurrentProcessId())
  createDir(root / "proc")
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  putEnv("RUNQUOTA_PROC_ROOT", root / "proc")
  putEnv("RUNQUOTA_CGROUP_FS_ROOT", root / "cg")
  writeFile(root / "proc" / "meminfo", "MemTotal: " & $(64'u64 * GiB div 1024) &
    " kB\nMemFree: 1 kB\nMemAvailable: " & $(60'u64 * GiB div 1024) & " kB\n")

  proc process(pid: uint64; rss: uint64; cpuSeconds = 0'u64; state = 'S';
               children: seq[uint64] = @[]; cgroup = "elsewhere";
               started = 100'u64) =
    let dir = root / "proc" / $pid
    createDir(dir / "task" / $pid)
    writeFile(dir / "status", "Name:\tx\nPPid:\t1\nVmRSS:\t" &
      $(rss div 1024) & " kB\n")
    writeFile(dir / "task" / $pid / "children", children.join(" "))
    writeFile(dir / "cgroup", "0::/" & cgroup & "\n")
    # A name with a bracket and a space, as a program may have one.
    writeFile(dir / "stat", $pid & " (a) b) " & state &
      " 1 1 1 0 -1 0 0 0 0 0 " & $(cpuSeconds * ticksPerSecond) & " 0 0 0 " &
      "20 0 1 0 " & $started & " 0 0\n")

  proc cgroup(name: string; memory: string; cpuSeconds: uint64;
              frozen = false; anon = 3 * GiB; procs = ""): LeaseWitness =
    result.path = root / "cg" / name
    createDir(result.path)
    writeFile(result.path / "memory.current", memory & "\n")
    writeFile(result.path / "memory.stat", "anon " & $anon & "\nfile 7\n")
    writeFile(result.path / "cpu.stat", "usage_usec " &
      $(cpuSeconds * 1_000_000) & "\nuser_usec 0\nsystem_usec 0\n")
    writeFile(result.path / "cgroup.events", "populated 1\nfrozen " &
      (if frozen: "1" else: "0") & "\n")
    writeFile(result.path / "cgroup.procs", procs)
    var info: Stat
    doAssert stat(cstring(result.path), info) == 0
    result.inode = uint64(info.st_ino)

  proc source(pid: uint64; witness = LeaseWitness()): LeaseUseSource =
    LeaseUseSource(childPid: pid, childStartStamp: 100,
      witnessPath: witness.path, witnessInode: witness.inode)

  proc before(cpuSeconds: uint64; whole = true): CpuWindow =
    ## One earlier reading.
    @[CpuReading(atMillis: 1, cpuMicros: cpuSeconds * 1_000_000,
      whole: whole)]

  proc use(source: LeaseUseSource; readings: CpuWindow; minutes: int64;
           cpuOn = true): LeaseUse =
    source.look(root / "proc", root / "cg").useOf(readings, cpuOn,
      1 + minutes * Minute)

  suite "what a lease uses":
    test "a tree that computes is working":
      process(101, 4 * GiB, cpuSeconds = 10, children = @[102'u64])
      process(102, 1 * GiB, cpuSeconds = 90)
      let got = source(101).use(before(40), 10)
      check got.word == luWorking
      check got.usedBytes == some(5 * GiB)
      check got.cpu.kind == cuKnown
      check got.cpu.cpuMillis == 60_000
      check got.cpu.windowMillis == 10 * Minute

    test "memory held without CPU time is idle, after five minutes":
      let own = cgroup("holds", $(4 * GiB), 41)
      process(111, 4 * GiB, cgroup = "holds")
      check source(111, own).use(before(41), 10).word == luIdle
      check source(111, own).use(before(41), 5).word == luIdle
      check source(111, own).use(before(41), 4).word == luNew

    test "one percent of a CPU is work":
      process(112, 4 * GiB, cgroup = "percent")
      let six = cgroup("percent", $(4 * GiB), 6)
      check source(112, six).use(before(0), 10).word == luWorking
      let five = cgroup("percent", $(4 * GiB), 5)
      check source(112, five).use(before(0), 10).word == luIdle

    test "work outside the lease's cgroup: never idle":
      let own = cgroup("outer", $(4 * GiB), 41)
      # A nested lease, or `systemd-run --scope`: beside it, by a name that
      # starts the same.
      process(113, 4 * GiB, cgroup = "outer", children = @[114'u64])
      process(114, 4 * GiB, cgroup = "outer-2")
      check source(113, own).use(before(41), 10).word == luUnknown
      # Its memory is charged there, and is the lease's all the same.
      check source(113, own).use(before(41), 10).usedBytes == some(8 * GiB)
      # Below it, its use is in the figures.
      process(114, 4 * GiB, cgroup = "outer/inner")
      check source(113, own).use(before(41), 10).word == luIdle
      check source(113, own).use(before(41), 10).usedBytes == some(4 * GiB)
      # It was outside at an earlier reading.
      check source(113, own).use(before(41, whole = false), 10).word ==
        luUnknown
      # What is seen of it works: that much is certain.
      check source(113, own).use(before(1, whole = false), 10).word ==
        luWorking

    test "a nested lease between two readings: never idle":
      let own = cgroup("nests", $(4 * GiB), 41)
      process(116, 4 * GiB, cgroup = "nests")
      var parent = source(116, own)
      check parent.use(before(41), 10).word == luIdle
      parent.nestedAtMillis = 5 * Minute
      check parent.use(before(41), 10).word == luUnknown
      # It was granted before the first reading, and has ended.
      check parent.use(@[CpuReading(atMillis: 5 * Minute + 1,
        cpuMicros: 41_000_000, whole: true)], 15).word == luIdle
      # It was, and still runs.
      parent.nestedNow = true
      check parent.use(@[CpuReading(atMillis: 5 * Minute + 1,
        cpuMicros: 41_000_000, whole: true)], 15).word == luUnknown

    test "a dead child's CPU time stays in the total until it is reaped":
      process(117, 20 * MiB, cpuSeconds = 10, children = @[118'u64])
      process(118, 0, cpuSeconds = 50, state = 'Z')
      let use = source(117).use(before(30), 10)
      check use.word == luWorking
      check use.cpu.cpuMillis == 30_000

    test "a lease without a cgroup of its own: never idle":
      # A daemonized worker, or one whose parent ignores SIGCHLD, is missing.
      process(115, 4 * GiB, cpuSeconds = 41)
      check source(115).use(before(41), 10).word == luUnknown

    test "a small tree without CPU time is not visible, never idle":
      # `systemd-run --wait`: the work is a unit's, elsewhere.
      process(121, 20 * MiB)
      check source(121).use(before(0), 10).word == luNotVisible
      check source(121).use(before(0), 1).word == luNotVisible
      check source(121).look(root / "proc", root / "cg").useOf(before(0), true,
        1 + Minute div 2).word == luNew
      # It read a large file: the page cache is not its own memory.
      process(122, 20 * MiB, cgroup = "cache")
      let cached = cgroup("cache", $(4 * GiB), 0, anon = 20 * MiB)
      check source(122, cached).use(before(0), 10).word == luNotVisible
      let grown = cgroup("cache", $(4 * GiB), 0, anon = SmallTreeBytes)
      check source(122, grown).use(before(0), 10).word == luIdle

    test "stopped: every process, not one of them":
      process(131, 4 * GiB, state = 'T', children = @[132'u64])
      process(132, GiB, state = 'T')
      check source(131).use(before(0), 10).word == luStopped
      process(132, GiB, state = 'S')
      check source(131).use(before(0), 10).word != luStopped
      # Every traced process shows `t` at each of its system calls.
      process(132, GiB, state = 't')
      check source(131).use(before(0), 10).word != luStopped
      # A worker that left the tree is still in the cgroup.
      process(133, GiB, state = 'T', cgroup = "left")
      process(134, GiB, state = 'R', cgroup = "left")
      let own = cgroup("left", $(2 * GiB), 900, procs = "133\n134\n")
      check source(133, own).use(before(0), 10).word == luWorking
      process(134, GiB, state = 'T', cgroup = "left")
      check source(133, own).use(before(0), 10).word == luStopped
      # One in a cgroup below it is not listed.
      writeFile(own.path / "cgroup.stat", "nr_descendants 1\n")
      check source(133, own).use(before(0), 10).word == luWorking

    test "frozen: the cgroup says so, while no process shows it":
      process(141, 4 * GiB, cgroup = "frozen")
      let own = cgroup("frozen", $(4 * GiB), 5, frozen = true)
      check source(141, own).use(before(5), 10).word == luFrozen
      # Without a witness: the cgroup its child is in.
      check source(141).use(before(0), 10).word == luFrozen

    test "the lease's own cgroup is read before the tree":
      process(151, 1 * MiB, cgroup = "own")
      let got = source(151, cgroup("own", $(3 * GiB), 400)).use(before(100), 10)
      check got.usedBytes == some(3 * GiB)
      check got.word == luWorking
      check got.cpu.cpuMillis == 300_000

    test "what cannot be read is unknown, never idle":
      let replaced = cgroup("replaced", $(3 * GiB), 0)
      let garbled = cgroup("garbled", "max", 0)
      process(161, 4 * GiB)
      var another = replaced
      inc another.inode
      for (why, source) in {
          "no process": source(999_999),
          "none reported": LeaseUseSource(),
          "a stranger with the child's number": LeaseUseSource(childPid: 161,
            childStartStamp: 99),
          "another cgroup of that name": source(161, another),
          "no number": source(161, garbled)}:
        checkpoint(why)
        let got = source.use(before(0), 10)
        check got.word == luUnknown
        check got.usedBytes.isNone
      # The memory is known here, the CPU time is not.
      checkpoint("the measurement is off")
      let off = source(161).use(@[], 10, cpuOn = false)
      check off.word == luUnknown
      check off.usedBytes == some(4 * GiB)

    test "a total that fell is unknown, and stays out of a later rise":
      process(162, 20 * MiB, cpuSeconds = 10)
      check source(162).use(before(50), 10).word == luUnknown
      # 100 s, of which a worker that left had 90. The rest then used 91 s.
      var readings = before(100)
      readings.note(CpuReading(atMillis: 5 * Minute, cpuMicros: 10_000_000))
      check readings.len == 1
      process(162, 20 * MiB, cpuSeconds = 101)
      check source(162).use(readings, 10).word == luWorking

    test "a lease without an older reading is new":
      process(171, 4 * GiB)
      check source(171).use(@[], 10).word == luNew

    test "the window keeps ten minutes":
      var readings: CpuWindow
      for minute in 0'i64 .. 30:
        readings.note(CpuReading(atMillis: minute * Minute,
          cpuMicros: uint64(minute)))
      check readings.len == LeaseCpuReadings
      check readings[^1].atMillis - readings[0].atMillis == 10 * Minute

  proc testDaemon(tag: string; cpuOn: bool): RunQuotaDaemon =
    let folder = root / tag
    createDir(folder)
    var config = defaultDaemonConfig(unixEndpoint(folder / "rq.sock"))
    config.cpuSlots = milliCpu(4000)
    config.memoryBytes = bytes(32'u64 * GiB)
    config.pressureSource = pressureSourceHost
    config.estimateDbPath = folder / "estimates.db"
    config.observationDbPath = folder / "observations.db"
    config.writeStatsDisabled = true
    config.cpuPressureFile = writeZeroCpuPressure(folder)
    config.loadFile = writeZeroLoad(folder)
    check applyDaemonMeasurementSwitches(config,
      ["lease-cpu=" & (if cpuOn: "on" else: "off")]) == ""
    check (measureLeaseCpu in daemonMeasurements(config)) == cpuOn
    result = initDaemon(config)
    result.sessions[1] = SessionRow(id: sessionId(1), name: "s")

  proc ask(daemon: var RunQuotaDaemon; memory: uint64; label = "t"): uint64 =
    let lease = daemon.createQueuedLease(sessionId(1), daemon.nextLeaseId,
      label, "", resourceVector(milliCpu(1000), bytes(memory)),
      priorityNormal, leasePurposeWork)
    daemon.leases[lease.id.value].expectedMemoryBytes = memory
    discard daemon.tryPromoteQueued()
    lease.id.value

  var lock, readers: Lock
  initLock(lock)
  initLock(readers)

  proc report(daemon: var RunQuotaDaemon; viewer: Viewer;
              again = true): JsonNode =
    if again:
      daemon.leaseUseRead = LeaseUseAnswer()
    readLeaseUse(daemon, lock, readers)
    parseJson(daemon.pressureJson(psAll, "", viewer, leaseUse = true))

  let everybody = Viewer(administrator: true)

  suite "the report":
    test "the largest unused first, with a note for each word that needs one":
      var daemon = testDaemon("order", cpuOn = true)
      process(201, 2 * GiB, state = 'T')
      process(202, 10 * MiB)
      let stopped = daemon.ask(4 * GiB, "stopped\nlabel")
      let waits = daemon.ask(16 * GiB, "waits")
      daemon.leases[stopped].childProcessId = 201
      daemon.leases[waits].childProcessId = 202
      readLeaseCpu(daemon, lock)
      check daemon.leaseCpuWindows.len == 2
      for window in daemon.leaseCpuWindows.mvalues:
        window.readings[0].atMillis -= 10 * Minute
      let answer = daemon.report(everybody)
      let leases = answer["lease_use"]["leases"]
      check leases.len == 2
      check leases[0]["lease_id"].getBiggestInt == BiggestInt(waits)
      check leases[0]["state"].getStr == "not_visible"
      check leases[1]["state"].getStr == "stopped"
      let text = renderPressureText($answer)
      checkpoint(text)
      check "Ask its owner before you continue or end it" in text
      check "It may only wait for work done elsewhere" in text
      check "stopped\nlabel" notin text
      check "The CPU time is off" notin text

    test "with the measurement off it says so, and shows memory and age":
      var daemon = testDaemon("off", cpuOn = false)
      process(211, 2 * GiB)
      let id = daemon.ask(4 * GiB)
      daemon.leases[id].childProcessId = 211
      let answer = daemon.report(everybody)
      let lease = answer["lease_use"]["leases"][0]
      check lease["used_bytes"].getBiggestInt == BiggestInt(2 * GiB)
      check lease["cpu_millis"].kind == JNull
      check lease["state"].getStr == "unknown"
      check lease["age_millis"].getBiggestInt >= 0
      check "The CPU time is off" in renderPressureText($answer)

    test "another owner's lease is shown by its figures only":
      var daemon = testDaemon("others", cpuOn = true)
      discard daemon.ask(4 * GiB, "secret-name")
      let answer = $daemon.report(Viewer(owner: some(4242'i64)))
      check "other_owner" in answer
      check "secret-name" notin answer

    test "another grant, process or cgroup starts a new window":
      var daemon = testDaemon("again", cpuOn = true)
      process(221, 2 * GiB, cgroup = "again")
      process(222, 2 * GiB, cgroup = "again")
      let own = cgroup("again", $(2 * GiB), 7)
      let id = daemon.ask(4 * GiB)
      daemon.leases[id].childProcessId = 221
      daemon.leases[id].childStartStamp = 100
      daemon.leases[id].witness = own
      proc firstWord(daemon: var RunQuotaDaemon): string =
        daemon.report(everybody)["lease_use"]["leases"][0]["state"].getStr
      readLeaseCpu(daemon, lock)
      # Old enough to call the lease idle, so that only the comparison keeps
      # the reading away from its successor.
      daemon.leaseCpuWindows[id].readings[0].atMillis -= 10 * Minute
      check daemon.firstWord == "idle"
      # A VM that was started again.
      daemon.leases[id].childProcessId = 222
      check daemon.firstWord == "new"
      daemon.leases[id].childProcessId = 221
      check daemon.firstWord == "idle"
      daemon.leases[id].grantSeq += 1000
      check daemon.firstWord == "new"
      readLeaseCpu(daemon, lock)
      check daemon.leaseCpuWindows[id].readings.len == 1
      daemon.leases[id].state = leaseStateFinished
      readLeaseCpu(daemon, lock)
      check daemon.leaseCpuWindows.len == 0

    test "an idle lease is shown with a warning":
      var daemon = testDaemon("warned", cpuOn = true)
      process(241, 2 * GiB, cgroup = "warned")
      let id = daemon.ask(4 * GiB)
      daemon.leases[id].childProcessId = 241
      daemon.leases[id].childStartStamp = 100
      daemon.leases[id].witness = cgroup("warned", $(2 * GiB), 7)
      readLeaseCpu(daemon, lock)
      daemon.leaseCpuWindows[id].readings[0].atMillis -= 10 * Minute
      let text = renderPressureText($daemon.report(everybody))
      checkpoint(text)
      check " idle: holds 4.0 GiB, uses 2.0 GiB" in text
      check "It may still wait for a GPU" in text

    test "a sub-lease is its parent's, another namespace's number is not read":
      var daemon = testDaemon("others-pids", cpuOn = true)
      process(251, 2 * GiB)
      let first = daemon.ask(4 * GiB)
      let second = daemon.ask(4 * GiB)
      daemon.leases[first].childProcessId = 251
      daemon.leases[second].childProcessId = 251
      daemon.leases[first].foreignPidNamespace = true
      daemon.leases[second].recharged = true
      let leases = daemon.report(everybody)["lease_use"]["leases"]
      check leases.len == 2
      for lease in leases:
        if lease["lease_id"].getBiggestInt == BiggestInt(first):
          check lease["used_bytes"].kind == JNull
          check lease["age_millis"].kind == JInt
        else:
          check lease["used_bytes"].getBiggestInt == BiggestInt(2 * GiB)
          # It is older than this run of the daemon knows.
          check lease["age_millis"].kind == JNull
      daemon.leases[second].parentLeaseId = first
      check daemon.report(everybody)["lease_use"]["leases"].len == 1
      check daemon.leaseUseSources()[0].nestedNow
      check daemon.leaseUseSources()[0].nestedAtMillis == 0
      daemon.grantQueuedLease(second, delivered = true)
      check daemon.leaseUseSources()[0].nestedAtMillis > 0
      daemon.leases[second].state = leaseStateFinished
      check not daemon.leaseUseSources()[0].nestedNow

    test "one reading serves the questions of two seconds":
      var daemon = testDaemon("kept", cpuOn = true)
      process(261, 2 * GiB)
      let id = daemon.ask(4 * GiB)
      daemon.leases[id].childProcessId = 261
      proc used(answer: JsonNode): BiggestInt =
        answer["lease_use"]["leases"][0]["used_bytes"].getBiggestInt
      check daemon.report(everybody).used == BiggestInt(2 * GiB)
      process(261, 3 * GiB)
      check daemon.report(everybody, again = false).used == BiggestInt(2 * GiB)
      daemon.leaseUseRead.atMillis -= LeaseUseKeptMillis
      check daemon.report(everybody, again = false).used == BiggestInt(3 * GiB)

    test "only the whole answer names the leases":
      check QueryPressureMessage(scope: psAll).namesLeases
      check not QueryPressureMessage(scope: psAll, groupName: "g").namesLeases
      for scope in PressureScope:
        check QueryPressureMessage(scope: scope).namesLeases == (scope == psAll)

    test "admission decides the same with the report and the measurement on":
      var decisions: array[bool, seq[string]]
      for on in [false, true]:
        var daemon = testDaemon("same-" & $on, cpuOn = on)
        process(231, 1 * MiB)
        for memory in [20'u64, 8, 6, 3, 1]:
          let id = daemon.ask(memory * GiB)
          if daemon.leases[id].state == leaseStateGranted:
            daemon.leases[id].childProcessId = 231
          if on:
            readLeaseCpu(daemon, lock)
            discard daemon.report(everybody)
          discard daemon.tryPromoteQueued()
          decisions[on].add($daemon.leases[id].state & " " &
            daemon.leases[id].queueDiagnostic.message)
      check decisions[true] == decisions[false]
      check decisions[true].len == 5

  removeDir(root)
  delEnv("RUNQUOTA_ENDPOINT_SCOPE")
  delEnv("RUNQUOTA_PROC_ROOT")
  delEnv("RUNQUOTA_CGROUP_FS_ROOT")
else:
  import ../../../tests/support/reasoned_skip
  platformUnavailable("t_lease_use", "Linux",
    "the figures are read from Linux's cgroups and process files")
