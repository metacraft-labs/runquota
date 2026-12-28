## The per-host budget file (`host_config`): what it accepts, what it refuses,
## and how it overlays the built-in defaults.
##
## The daemon is host-wide, so whichever process starts it sets the budget for
## every workspace on the host. Observed on a 125.6 GiB Windows workstation: the
## only daemon had been auto-spawned by another workspace with
## `--memory-bytes 17179869184`, and refused a provider compile. The budget now
## comes from `hostConfigPath`. These cases pin the reader's contract: the
## documented subset is read exactly, everything else is refused with the file
## and line (a half-read budget file looks configured and is not), and a missing
## file is the empty configuration.

import std/[options, os, strutils, tables, unittest]

import runquota_core
import runquota_daemon
import runquota_daemon/host_config
import runquota_daemon/host_memory
import runquota_ipc

const sample = """
# Budget for this workstation.
schema = "runquota.host-config.v1"

[machine]
memory_bytes = 103_079_215_104   # 96 GiB
cpu_milli    = 16000

[pools]
compile = 8
fetch   = 2
"""

proc refusal(text: string): string =
  try:
    discard parseHostConfig(text, "host.toml")
  except HostConfigError as err:
    return err.msg
  checkpoint "accepted: " & text
  fail()

suite "host config":
  test "reads the documented shape":
    let host = parseHostConfig(sample, "host.toml")
    check host.memoryBytes == some(103_079_215_104'u64)
    check host.cpuMilli == some(16000'u64)
    check host.pools["compile"] == 8'u32
    check host.pools["fetch"] == 2'u32
    check host.sourcePath == "host.toml"

  test "a write-bandwidth figure is read, reported in config, and optional":
    # `[machine] write_bytes_per_sec`: reported beside measured write rates,
    # never admitted against, so it only has to read back and recompute.
    let host = parseHostConfig("schema = \"runquota.host-config.v1\"\n" &
      "[machine]\nwrite_bytes_per_sec = 500_000_000\n", "host.toml")
    check host.writeBytesPerSec == some(500_000_000'u64)
    var config = defaultDaemonConfig()
    config.resolveBudget(host)
    check config.writeBytesPerSec == 500_000_000'i64
    config.resolveBudget(parseHostConfig(
      "schema = \"runquota.host-config.v1\"\n", "host.toml"))
    check config.writeBytesPerSec == 0'i64
    check refusal("[machine]\nwrite_bytes_per_sec = 0\n").contains("positive")
    let key = parseHostConfigKey("machine.write_bytes_per_sec")
    check parseHostConfigValue(key, "500MB") == 500_000_000'u64

  test "every key is optional":
    let host = parseHostConfig("schema = \"runquota.host-config.v1\"\n",
      "host.toml")
    check host.memoryBytes.isNone
    check host.cpuMilli.isNone
    check host.pools.len == 0

  test "refuses what it does not model, naming file and line":
    check refusal("schema = \"runquota.host-config.v2\"\n").contains(
      "host.toml:1:")
    check refusal("[network.x]\n").contains("not a bare key")
    check refusal("[[machine]]\n").contains("unsupported table header")
    check refusal("[machine]\nmemory bytes = 5\n").contains("not a bare key")
    check refusal("[network]\nmtu x = 1\n").contains("not a bare key")
    check refusal("[network]\nmtu\n").contains("expected `key = value`")
    check refusal("[machine]\nmemory_bytes = 1.5e9\n").contains("integer")
    check refusal("[machine]\nmemory_bytes = -1\n").contains("integer")
    check refusal("[machine]\nmemory_bytes = 0x10\n").contains("integer")
    check refusal("[machine]\nmemory_bytes = 1__0\n").contains("integer")
    check refusal("[machine]\nmemory_bytes = 0\n").contains("positive")
    check refusal("[machine]\nmemory_bytes\n").contains("key = value")
    check refusal("[pools]\ncompile = 4294967296\n").contains("out of range")
    check refusal("[machine]\ncpu_milli = 4294967296\n").contains(
      "out of range")
    check refusal("[pools]\ncompile = [1, 2]\n").contains("integer")
    check refusal("[pools]\ncompile = 0\n").contains("positive")

  test "a key or table it does not model is named and skipped; the rest applies":
    # The daemon guide, "Unknown keys and tables".
    # Mutation: a reader that refuses again fails the parse; one that skips
    # a whole known table, or the table after an unknown one, loses the
    # budget or the pool checked here; one that drops the entries fails the
    # list.
    let host = parseHostConfig(
      "schema = \"runquota.host-config.v1\"\n" &           # 1
      "colour = \"blue\"\n" &                              # 2
      "[machine]\n" &                                      # 3
      "cpu_milli = 4000\n" &                               # 4
      "memory-bytes = 5\n" &                               # 5
      "[network]\n" &                                      # 6
      "mtu = 9000\n" &                                     # 7
      "memory_bytes = 1\n" &                               # 8
      "[pools]\n" &                                        # 9
      "compile = 3\n" &                                    # 10
      "[enforcement]\n" &                                  # 11
      "cgroups = \"off\"\n" &                              # 12
      "cpu-weight = \"on\"\n" &                            # 13
      "[reservation.ci]\n" &                               # 14
      "cpu = 1000\n", "host.toml")                         # 15
    check host.cpuMilli == some(4000'u64)
    # `memory_bytes` under the unknown [network] is that table's, not
    # [machine]'s: skipped with it.
    check host.memoryBytes.isNone
    check host.pools["compile"] == 3'u32
    check host.enforcementCgroups == some(false)
    check host.reservations.hasKey("ci")
    var seen: seq[string] = @[]
    for entry in host.skipped:
      seen.add($entry.line & " " & entry.section & " " & entry.key)
    check seen == @["2  colour", "5 machine memory-bytes", "6 network ",
      "13 enforcement cpu-weight", "15 reservation.ci cpu"]
    check host.skipped[0].skippedText() ==
      "host.toml:2: unknown top-level key `colour`, skipped " &
      "(runquota host configuration)"
    check host.skipped[1].skippedText() ==
      "host.toml:5: unknown key `memory-bytes` in [machine], skipped " &
      "(runquota host configuration)"
    check host.skipped[2].skippedText() ==
      "host.toml:6: unknown table `[network]` and its keys, skipped " &
      "(runquota host configuration)"

  test "a known key's bad value is still refused, next to a skipped key":
    # The skip is for keys the reader does not model, not for values it
    # refuses: a file is never half-applied.
    check refusal("[machine]\nmtu = 1\ncpu_milli = 0\n").contains(
      "host.toml:3:")
    check refusal("schema = \"runquota.host-config.v2\"\ncolour = 1\n").contains(
      "host.toml:1:")

  test "a [pools] key outside the bare-key rule is refused, as config set refuses it":
    # The file's keys are bare TOML keys (`A-Z a-z 0-9 _ -`), so a pool whose
    # name has a `.` or `/` cannot be sized in the file. The reader used to
    # take whatever preceded the `=` as the pool name, so a hand edit sized
    # pools that `runquota config set` refuses to write.
    for key in ["a.b", "my pool", "host/linker", "nim_pty.pty-serial",
        "\"compile\"", "'compile'", "pöol"]:
      let msg = refusal("[pools]\n" & key & " = 3\n")
      checkpoint key & " -> " & msg
      check msg.contains("host.toml:2:")
      check msg.contains("letters, digits, `_` or `-`")
      expect HostConfigError:
        discard parseHostConfigKey("pools." & key)
    # The rule is the same one on both sides: what the reader accepts, the
    # CLI accepts, and the edge characters of the rule are inside it.
    let host = parseHostConfig("[pools]\nA-z_09 = 3\n", "host.toml")
    check host.pools["A-z_09"] == 3'u32
    check parseHostConfigKey("pools.A-z_09").name == "A-z_09"

  test "a missing file is the empty configuration, and is not created":
    let dir = getTempDir() / "runquota-t-host-config-missing"
    removeDir(dir)
    let host = readHostConfig(dir / "runquotad.toml")
    check host.memoryBytes.isNone
    check host.cpuMilli.isNone
    check host.pools.len == 0
    check host.sourcePath == ""
    check not dirExists(dir)

  test "reads a file from disk":
    let dir = getTempDir() / "runquota-t-host-config-present"
    removeDir(dir)
    createDir(dir)
    writeFile(dir / "runquotad.toml", sample)
    let host = readHostConfig(dir / "runquotad.toml")
    check host.memoryBytes == some(103_079_215_104'u64)
    check host.sourcePath == dir / "runquotad.toml"
    removeDir(dir)

  test "overlays set keys onto the defaults and leaves the rest":
    var config = defaultDaemonConfig(defaultEndpoint())
    let cpuBefore = config.cpuSlots
    config.applyHostConfig(parseHostConfig(
      "[machine]\nmemory_bytes = 103079215104\n[pools]\ncompile = 3\n",
      "host.toml"))
    check uint64(config.memoryBytes) == 103_079_215_104'u64
    check uint32(config.cpuSlots) == uint32(cpuBefore)
    check config.namedPoolCaps["compile"] == 3'u32

  test "an empty host file changes nothing":
    let pristine = defaultDaemonConfig(defaultEndpoint())
    var config = pristine
    config.applyHostConfig(readHostConfig(
      getTempDir() / "runquota-t-host-config-none" / "runquotad.toml"))
    check uint64(config.memoryBytes) == uint64(pristine.memoryBytes)
    check uint32(config.cpuSlots) == uint32(pristine.cpuSlots)
    check config.namedPoolCaps.len == pristine.namedPoolCaps.len

suite "host config: the built-in memory budget":
  test "is 75% of physical memory":
    check DefaultMemoryBudgetPercent == 75'u64
    check defaultMemoryBudgetBytes(128'u64 * 1024'u64 * 1024'u64 * 1024'u64) ==
      96'u64 * 1024'u64 * 1024'u64 * 1024'u64
    check defaultMemoryBudgetBytes(8'u64 * 1024'u64 * 1024'u64 * 1024'u64) ==
      6'u64 * 1024'u64 * 1024'u64 * 1024'u64
    # Not a multiple of 100: the remainder is carried, not dropped.
    check defaultMemoryBudgetBytes(1001'u64) == 750'u64
    check defaultMemoryBudgetBytes(high(uint64)) > high(uint64) div 4'u64 * 2'u64

  test "falls back to the old constant only when memory cannot be read":
    check defaultMemoryBudgetBytes(0'u64) == FallbackMemoryBudgetBytes
    check FallbackMemoryBudgetBytes == 17_179_869_184'u64

  test "is what defaultDaemonConfig uses on this host":
    let physical = hostPhysicalMemoryBytes(memoryProcRootFromEnvironment())
    # Every platform RunQuota runs on reads it; a 0 here is a broken backend.
    check physical > 0'u64
    let config = defaultDaemonConfig(defaultEndpoint())
    check uint64(config.memoryBytes) == defaultMemoryBudgetBytes(physical)
    check uint64(config.builtinMemoryBytes) == uint64(config.memoryBytes)
    check uint64(config.memoryBytes) < physical

suite "host config: editing":
  proc edited(text, key, value: string; unset = false): string =
    let dir = getTempDir() / ("runquota-t-host-config-edit-" &
      $getCurrentProcessId())
    removeDir(dir)
    createDir(dir)
    defer: removeDir(dir)
    writeFile(dir / "runquotad.toml", text)
    var changed = false
    editHostConfig(dir / "runquotad.toml", key, value, unset, changed)

  test "set replaces the key's line and keeps every other line":
    let after = edited(sample, "machine.memory_bytes", "64GiB")
    check "memory_bytes = 68719476736   # 64 GiB" in after
    check "103_079_215_104" notin after
    check "# Budget for this workstation." in after
    check "cpu_milli    = 16000" in after
    let host = parseHostConfig(after, "t")
    check host.memoryBytes == some(68_719_476_736'u64)
    check host.pools["fetch"] == 2'u32

  test "set adds a key to its table, and a table the file lacks":
    let after = edited("schema = \"runquota.host-config.v1\"\n[machine]\n" &
      "cpu_milli = 4000\n", "pools.link", "2")
    let host = parseHostConfig(after, "t")
    check host.pools["link"] == 2'u32
    check host.cpuMilli == some(4000'u64)
    let more = edited(after, "machine.memory_bytes", "1000")
    let host2 = parseHostConfig(more, "t")
    check host2.memoryBytes == some(1000'u64)
    # Added inside [machine], not after [pools].
    check more.find("memory_bytes") < more.find("[pools]")

  test "unset removes the key and nothing else":
    let after = edited(sample, "pools.compile", "", unset = true)
    let host = parseHostConfig(after, "t")
    check not host.pools.hasKey("compile")
    check host.pools["fetch"] == 2'u32
    check host.memoryBytes == some(103_079_215_104'u64)

  test "refuses what the daemon would refuse, before writing anything":
    for (key, value) in [("machine.memory", "1"), ("network.x", "1"),
                         ("machine.memory_bytes", "0"),
                         ("machine.memory_bytes", "-1"),
                         ("machine.memory_bytes", "1.5GiB"),
                         ("machine.cpu_milli", "4294967296"),
                         ("pools.a b", "1"), ("pools.compile", "0")]:
      var refused = false
      try:
        discard edited(sample, key, value)
      except HostConfigError:
        refused = true
      checkpoint key & " = " & value
      check refused

  test "an absent file starts from the template, which changes no budget":
    let host = parseHostConfig(HostConfigTemplate, "t")
    check host.memoryBytes.isNone
    check host.cpuMilli.isNone
    check host.pools.len == 0
    let dir = getTempDir() / ("runquota-t-host-config-new-" &
      $getCurrentProcessId())
    removeDir(dir)
    createDir(dir)
    defer: removeDir(dir)
    var changed = false
    let text = editHostConfig(dir / "runquotad.toml", "machine.cpu_milli",
      "12000", false, changed)
    check changed
    check "# RunQuota host budget." in text
    check parseHostConfig(text, "t").cpuMilli == some(12000'u64)
    # Computing the edit wrote nothing.
    check not fileExists(dir / "runquotad.toml")

  test "writes atomically, and never creates the directory":
    let dir = getTempDir() / ("runquota-t-host-config-write-" &
      $getCurrentProcessId())
    removeDir(dir)
    expect HostConfigError:
      writeHostConfigAtomically(dir / "runquotad.toml", sample)
    check not dirExists(dir)
    createDir(dir)
    # Whatever the umask: a folder its group may write is refused for writing.
    setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
    defer: removeDir(dir)
    writeHostConfigAtomically(dir / "runquotad.toml", sample)
    check readFile(dir / "runquotad.toml") == sample
    writeHostConfigAtomically(dir / "runquotad.toml", HostConfigTemplate)
    check readFile(dir / "runquotad.toml") == HostConfigTemplate
    # No temporary file is left beside it.
    var entries = 0
    for _ in walkDir(dir):
      inc entries
    check entries == 1

suite "host config: the memory cap's default":
  # The operator's 2026-11-29 decision: the per-task memory cap is on (kill)
  # by default on Linux and macOS, and stays off on Windows until its own
  # overhead gate is settled. A launcher reads the mode from the host file,
  # so these pin what it reads when the file is silent, and that the file
  # can still turn the cap off.
  test "kill on Linux and macOS, off on Windows and on any other OS":
    check defaultMemoryCapMode("linux") == mcmKill
    check defaultMemoryCapMode("macos") == mcmKill
    check defaultMemoryCapMode("windows") == mcmOff
    check defaultMemoryCapMode("freebsd") == mcmOff

  test "a missing host file gives this OS's default":
    let dir = getTempDir() / ("runquota-t-host-config-cap-missing-" &
        $getCurrentProcessId())
    removeDir(dir)
    var problem = "stale"
    check enforcementMemoryCapMode(problem, dir / "runquotad.toml") ==
      defaultMemoryCapMode()
    check problem == ""
    when defined(linux) or defined(macosx):
      check enforcementMemoryCapMode(problem, dir / "runquotad.toml") ==
        mcmKill

  test "a file without the key gives the default; the key overrides it":
    let dir = getTempDir() / ("runquota-t-host-config-cap-key-" &
        $getCurrentProcessId())
    removeDir(dir)
    createDir(dir)
    defer: removeDir(dir)
    let path = dir / "runquotad.toml"
    writeFile(path, "[enforcement]\nmemoryCapFactor = 2\n")
    var problem = "stale"
    check enforcementMemoryCapMode(problem, path) ==
      defaultMemoryCapMode()
    check problem == ""
    for (value, mode) in [("off", mcmOff), ("advisory", mcmAdvisory),
                          ("kill", mcmKill)]:
      writeFile(path, "[enforcement]\nmemoryCap = \"" & value & "\"\n")
      check enforcementMemoryCapMode(problem, path) == mode
      check problem == ""

  test "a file that does not parse gives the default, with the reason":
    let dir = getTempDir() / ("runquota-t-host-config-cap-bad-" &
        $getCurrentProcessId())
    removeDir(dir)
    createDir(dir)
    defer: removeDir(dir)
    let path = dir / "runquotad.toml"
    writeFile(path, "[enforcement]\nmemoryCap = \"sometimes\"\n")
    var problem = ""
    check enforcementMemoryCapMode(problem, path) ==
      defaultMemoryCapMode()
    check "memoryCap" in problem

suite "host config: placement's default":
  test "on by default on Linux, off elsewhere; the file's setting wins":
    # Placement passed its overhead gate on 2026-11-29 once its trees were
    # spawned with clone3, so a host file that does not set
    # `[enforcement] cgroups` gets it on Linux. The setting tells a silent
    # file from one that names the value, because only a default that
    # cannot be had resolves to off. Mutation: the old default (off).
    check DefaultCgroupsOn == defined(linux)
    let dir = getTempDir() / ("rq-cgroups-default-" & $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    var problem = ""
    let absent = dir / "absent.toml"
    check enforcementCgroupsSetting(problem, absent).isNone
    check problem == ""
    check enforcementCgroupsOn(problem, absent) == DefaultCgroupsOn
    let silent = dir / "silent.toml"
    writeFile(silent, "[enforcement]\nmemoryCap = \"kill\"\n")
    check enforcementCgroupsSetting(problem, silent).isNone
    check enforcementCgroupsOn(problem, silent) == DefaultCgroupsOn
    for (text, value) in [("on", true), ("off", false)]:
      let path = dir / (text & ".toml")
      writeFile(path, "[enforcement]\ncgroups = \"" & text & "\"\n")
      check enforcementCgroupsSetting(problem, path) == some(value)
      check enforcementCgroupsOn(problem, path) == value
    # An unreadable file: the default, and why.
    let broken = dir / "broken.toml"
    writeFile(broken, "[enforcement]\ncgroups = \"sometimes\"\n")
    check enforcementCgroupsSetting(problem, broken).isNone
    check problem.len > 0
    check enforcementCgroupsOn(problem, broken) == DefaultCgroupsOn

suite "host config: [fleet]":
  # WHAT IS GUARDED: the hub is https://, or http:// only to a loopback
  # address (127.0.0.1, [::1], localhost, with a port or a path), never
  # plain HTTP across a network; hub-ca-file is read as an absolute path,
  # and an https hub without one is still accepted here, because the
  # shipper refuses it and records why, and the daemon never contacts the
  # hub. Mutations: the loopback rule matching any http:// URL; a prefix
  # match letting `http://127.0.0.10` through; user information accepted
  # (`http://127.0.0.1:80@evil.example` is evil.example).
  proc fleet(keys: string): string =
    "schema = \"runquota.host-config.v1\"\n[fleet]\n" & keys & "\n"

  test "the hub: https, or http on a loopback address only":
    for hub in ["https://runquota-hub.example.invalid",
                "http://127.0.0.1:8123", "http://[::1]/", "http://localhost",
                "http://localhost:9000/v1"]:
      checkpoint hub
      check parseHostConfig(fleet("hub = \"" & hub & "\""),
        "host.toml").fleetHub == hub
    # The last two carry user information: the host is the part after the
    # `@`, so neither names a loopback hub.
    for hub in ["http://hub.example.invalid", "http://127.0.0.10",
                "http://localhost.example.invalid", "http://10.0.0.1:80",
                "ftp://127.0.0.1", "https://",
                "http://127.0.0.1:80@evil.example/",
                "http://localhost:x@evil.example"]:
      checkpoint hub
      check "[fleet] hub must be" in refusal(fleet("hub = \"" & hub & "\""))

  test "hub-ca-file is an absolute path; an https hub may lack it here":
    let host = parseHostConfig(fleet("hub = \"https://h.example.invalid\"\n" &
      "hub-ca-file = \"/etc/runquota/fleet-hub-ca.pem\""), "host.toml")
    check host.fleetHubCaFile == "/etc/runquota/fleet-hub-ca.pem"
    check "hub-ca-file must be an absolute" in refusal(fleet(
      "hub-ca-file = \"ca.pem\""))
    check parseHostConfig(fleet("hub = \"https://h.example.invalid\""),
      "host.toml").fleetHubCaFile == ""
