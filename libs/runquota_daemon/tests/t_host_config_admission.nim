## The `[admission]` table of the host budget file: what the reader accepts
## and refuses, how the file and the `--admission-max-wait-millis` flag
## combine, and what `runquota config set` writes for these keys.
##
## The decisions pinned here:
##
## * `order` must name only the five keys, none twice, at least one; anything
##   else makes the file not parse (the daemon does not start, a reload is
##   refused and changes nothing);
## * `max-wait` is a duration; the flag wins over the file, for the launch and
##   across reloads, and the reload answer names the key it pins;
## * an absent key is the default, so removing it under a running daemon puts
##   the default back.
##
## NO MOCKS. A real `RunQuotaDaemon` object reads a real TOML file in a
## scratch directory, as `t_host_config_reload` does; the end-to-end order
## through a real `runquotad` is `tests/integration/t_session_group_admission`.
##
## Each case names the change that makes it fail.

import std/[options, os, strutils, tables, unittest]

import runquota_admission
import runquota_core
import runquota_daemon {.all.}
import runquota_daemon/host_config
import runquota_daemon/host_load

const GiB = 1024'u64 * 1024'u64 * 1024'u64

const Head = "schema = \"runquota.host-config.v1\"\n"

var scratchRoots: seq[string] = @[]

proc scratch(tag: string): string =
  result = getTempDir() / ("runquota-admission-config-" & tag & "-" &
    $getCurrentProcessId())
  removeDir(result)
  createDir(result)
  scratchRoots.add(result)

proc parsed(text: string): HostConfig =
  parseHostConfig(Head & text, "test.toml")

proc refusal(text: string): string =
  ## The reader's message for `text`, or "" when it accepted it.
  try:
    discard parsed(text)
    ""
  except HostConfigError as err:
    err.msg

proc testDaemon(root: string; flags = BudgetFlags()): RunQuotaDaemon =
  ## A daemon laid out the way `runquotad` lays one out: built-in defaults,
  ## then the file at `root/runquotad.toml`, then `flags`.
  var config = DaemonConfig(
    daemonId: 1'u64,
    cpuSlots: milliCpu(4000),
    memoryBytes: bytes(2'u64 * GiB),
    builtinCpuSlots: milliCpu(4000),
    builtinMemoryBytes: bytes(2'u64 * GiB),
    ioSlots: 8'u32,
    machines: initTable[string, MachineCapacity](),
    cpuShareGroups: initTable[string, CpuShareGroup](),
    namedPoolCaps: initTable[string, uint32](),
    version: "test",
    pressureSource: pressureSourceUnavailable,
    estimateDbPath: root / "estimates.db",
    estimateQueueCapacity: 8,
    observationDbPath: root / "observations.db",
    hostConfigPath: root / "runquotad.toml",
    budgetFlags: flags)
  let host = readHostConfig(config.hostConfigPath)
  config.resolveBudget(host)
  config.hostConfigSource = host.sourcePath
  initDaemon(config)

suite "the [admission] table":
  test "every key, read":
    let host = parsed("[admission]\n" &
      "order = [\"starvation\", \"fair-share\", \"arrival\"]  # equal shares\n" &
      "max-wait = \"90s\"\n" &
      "share-between-users = \"none\"\n")
    check host.admissionOrder == some(@["starvation", "fair-share", "arrival"])
    check host.admissionMaxWaitMillis == some(90_000'i64)
    check host.shareBetweenUsers == some("none")

  test "the I/O gate's keys: thresholds and the io-heavy rate":
    let host = parsed("[admission]\n" &
      "io-pressure-high = \"70\"\n" &
      "io-pressure-low = \"25.5\"\n" &
      "io-heavy-rate = \"128MiB\"\n")
    check host.ioPressureHighPct == some(70.0)
    check host.ioPressureLowPct == some(25.5)
    check host.ioHeavyRateBytes == some(128'u64 * 1024'u64 * 1024'u64)
    for (spelled, bytes) in [("67108864", 67108864'u64),
        ("64MiB/s", 67108864'u64), ("500MB/s", 500_000_000'u64),
        ("1GiB", 1073741824'u64), ("512 KiB", 524288'u64)]:
      check parsed("[admission]\nio-heavy-rate = \"" & spelled & "\"\n").
        ioHeavyRateBytes == some(bytes)
    let absent = parsed("[admission]\n")
    check absent.ioPressureHighPct.isNone
    check absent.ioPressureLowPct.isNone
    check absent.ioHeavyRateBytes.isNone
    check DefaultIoHeavyRateBytes == 64'u64 * 1024'u64 * 1024'u64
    for (text, needle) in [
        ("[admission]\nio-pressure-high = \"101\"\n", "io-pressure-high"),
        ("[admission]\nio-heavy-rate = \"0\"\n", "io-heavy-rate must be"),
        ("[admission]\nio-heavy-rate = \"fast\"\n", "io-heavy-rate must be"),
        ("[admission]\nio-heavy-rate = \"64MiB/h\"\n", "io-heavy-rate must be"),
        # Low above high, once the defaults fill the absent one (60): the
        # gate would reopen at once.
        ("[admission]\nio-pressure-low = \"70\"\n",
          "io-pressure-low (70.0) is above io-pressure-high (60.0)")]:
      let message = refusal(text)
      check needle in message
      if needle notin message:
        echo "  for ", text.escape, ": ", message
    # `runquota config set` knows them.
    for key in ["admission.io-pressure-high", "admission.io-pressure-low",
                "admission.io-heavy-rate"]:
      check $parseHostConfigKey(key) == key

  test "the memory-pressure gate's keys: thresholds with a gap, and times":
    # Mutations: accepting a high less than 10 above low (an order
    # check alone accepts 24 over 15); accepting a zero or unitless time;
    # `config set` not knowing a key.
    let host = parsed("[admission]\n" &
      "memory-pressure-high = \"50\"\n" &
      "memory-pressure-low = \"20.5\"\n" &
      "memory-pressure-min-hold = \"45s\"\n" &
      "memory-pressure-max-hold = \"10m\"\n" &
      "memory-pressure-open-step = \"2500ms\"\n")
    check host.memoryPressureHighPct == some(50.0)
    check host.memoryPressureLowPct == some(20.5)
    check host.memoryPressureMinHoldMillis == some(45_000'i64)
    check host.memoryPressureMaxHoldMillis == some(600_000'i64)
    check host.memoryPressureOpenStepMillis == some(2_500'i64)
    let absent = parsed("[admission]\n")
    check absent.memoryPressureHighPct.isNone
    check absent.memoryPressureLowPct.isNone
    check absent.memoryPressureMinHoldMillis.isNone
    check absent.memoryPressureMaxHoldMillis.isNone
    check absent.memoryPressureOpenStepMillis.isNone
    let refused = [
      ("[admission]\nmemory-pressure-high = \"101\"\n",
        "memory-pressure-high must be a percentage"),
      ("[admission]\nmemory-pressure-low = \"-1\"\n",
        "memory-pressure-low must be a percentage"),
      # Less than 10 above the other, once the default fills it: 24 over
      # the default low (15), and the default high (40) over 31.
      ("[admission]\nmemory-pressure-high = \"24\"\n",
        "memory-pressure-high (24.0) is less than 10.0 above " &
        "memory-pressure-low (15.0)"),
      ("[admission]\nmemory-pressure-low = \"31\"\n",
        "memory-pressure-high (40.0) is less than 10.0 above " &
        "memory-pressure-low (31.0)"),
      ("[admission]\nmemory-pressure-min-hold = \"0s\"\n",
        "memory-pressure-min-hold must be a positive duration"),
      ("[admission]\nmemory-pressure-max-hold = \"300\"\n",
        "memory-pressure-max-hold must be a positive duration"),
      ("[admission]\nmemory-pressure-open-step = \"0ms\"\n",
        "memory-pressure-open-step must be a positive duration")]
    for (text, needle) in refused:
      let message = refusal(text)
      check needle in message
      if needle notin message:
        echo "  for ", text.escape, ": ", message
    # A gap of exactly 10 is enough.
    check refusal("[admission]\nmemory-pressure-high = \"25\"\n") == ""
    # `runquota config set` knows them.
    for key in ["admission.memory-pressure-high",
                "admission.memory-pressure-low",
                "admission.memory-pressure-min-hold",
                "admission.memory-pressure-max-hold",
                "admission.memory-pressure-open-step"]:
      check $parseHostConfigKey(key) == key

  test "absent keys stay absent":
    let host = parsed("[admission]\n")
    check host.admissionOrder.isNone
    check host.admissionMaxWaitMillis.isNone
    check host.shareBetweenUsers.isNone

  test "durations":
    var millis = -1'i64
    check parseDurationMillis("1500ms", millis) and millis == 1500
    check parseDurationMillis("120s", millis) and millis == 120_000
    check parseDurationMillis("2m", millis) and millis == 120_000
    check parseDurationMillis("0s", millis) and millis == 0
    for bad in ["", "s", "120", "1.5s", "-1s", "12h", "1 s",
        "9999999999999999999s"]:
      check not parseDurationMillis(bad, millis)
    check parsed("[admission]\nmax-wait = \"0s\"\n").admissionMaxWaitMillis ==
      some(0'i64)

  test "an unknown, repeated or empty order is refused with its line":
    # Accepting any of these would start a daemon on an order nobody wrote.
    check "test.toml:3: unknown admission order key `fairness`" in
      refusal("[admission]\norder = [\"starvation\", \"fairness\"]\n")
    check "test.toml:3: admission order lists `arrival` twice" in
      refusal("[admission]\norder = [\"arrival\", \"priority\", \"arrival\"]\n")
    check "test.toml:3: admission order is empty" in
      refusal("[admission]\norder = []\n")

  test "everything else outside the subset is refused":
    for (text, needle) in [
        ("[admission]\norder = \"arrival\"\n", "one-line array"),
        ("[admission]\norder = [arrival]\n", "double-quoted"),
        ("[admission]\norder = [\"arr\\\"ival\"]\n", "unsupported string"),
        ("[admission]\norder = [\"starvation\",\n", "one-line array"),
        ("[admission]\nmax-wait = 120\n", "double-quoted"),
        ("[admission]\nmax-wait = \"two minutes\"\n", "max-wait must be"),
        ("[admission]\nshare-between-users = \"fair\"\n",
          "share-between-users must be drf or none"),
        ("[admission]\nshare-between-users = drf\n", "double-quoted"),
        # `oversubscription` is a key (a quoted fraction) since classes
        # and the oversubscription target were added.
        ("[admission]\noversubscription = 0\n", "double-quoted"),
        ("[admission]\noversubmission = \"0\"\n",
            "unknown key `oversubmission`"),
        ("[admissions]\n", "unknown table")]:
      let message = refusal(text)
      check needle in message
      if needle notin message:
        echo "  for ", text.escape, ": ", message

  test "the file's keys are the admission library's keys":
    # The reader keeps its own list (it is standard-library only); a key added
    # to one and not the other would be refused, or accepted and then
    # rejected by the daemon.
    var names: seq[string] = @[]
    for key in AdmissionKey:
      names.add($key)
    check names == @AdmissionOrderKeys
    var shares: seq[string] = @[]
    for share in ShareBetweenUsers:
      shares.add($share)
    check shares == @ShareBetweenUsersValues
    var keys: seq[AdmissionKey]
    var error = ""
    check parseAdmissionOrder(AdmissionOrderKeys, keys, error)

suite "the admission policy in force":
  test "no file: the defaults":
    let root = scratch("defaults")
    let daemon = testDaemon(root)
    check daemon.config.admissionOrder == @DefaultAdmissionOrder
    check daemon.config.admissionMaxWaitMillis == DefaultMaxWaitMillis
    check daemon.config.shareBetweenUsers == sbuDrf

  test "the file's keys are put in force, and a reload takes them back":
    # Ignoring the file's order (hard-coding the default) fails the first
    # three checks; keeping the last file's values after the keys are removed
    # fails the last three.
    let root = scratch("file")
    writeFile(root / "runquotad.toml", Head & "[admission]\n" &
      "order = [\"starvation\", \"fair-share\", \"arrival\"]\n" &
      "max-wait = \"45s\"\nshare-between-users = \"none\"\n")
    var daemon = testDaemon(root)
    check daemon.config.admissionOrder == @[akStarvation, akFairShare,
      akArrival]
    check daemon.config.admissionMaxWaitMillis == 45_000'i64
    check daemon.config.shareBetweenUsers == sbuNone
    writeFile(root / "runquotad.toml", Head)
    discard daemon.reloadHostConfig()
    check daemon.config.admissionOrder == @DefaultAdmissionOrder
    check daemon.config.admissionMaxWaitMillis == DefaultMaxWaitMillis
    check daemon.config.shareBetweenUsers == sbuDrf

  test "the max-wait flag wins over the file, across reloads":
    # Letting the file override the flag on reload makes the flag mean
    # "until someone edits the file".
    let root = scratch("flag")
    writeFile(root / "runquotad.toml", Head & "[admission]\n" &
      "max-wait = \"45s\"\n")
    var daemon = testDaemon(root,
      BudgetFlags(admissionMaxWaitMillis: some(1500'i64)))
    check daemon.config.admissionMaxWaitMillis == 1500'i64
    writeFile(root / "runquotad.toml", Head & "[admission]\n" &
      "max-wait = \"10s\"\n")
    let answer = daemon.reloadHostConfig()
    check daemon.config.admissionMaxWaitMillis == 1500'i64
    check "admission.max-wait" in answer.pinnedByFlags
    # Without the flag the file's value is in force, and nothing is pinned.
    var unpinned = testDaemon(root)
    check unpinned.config.admissionMaxWaitMillis == 10_000'i64
    check "admission.max-wait" notin unpinned.reloadHostConfig().pinnedByFlags

  test "a reload whose order does not parse changes nothing":
    let root = scratch("broken")
    writeFile(root / "runquotad.toml", Head & "[admission]\n" &
      "order = [\"fair-share\", \"arrival\"]\nmax-wait = \"30s\"\n")
    var daemon = testDaemon(root)
    writeFile(root / "runquotad.toml", Head & "[admission]\n" &
      "order = [\"fair-share\", \"fair-share\"]\nmax-wait = \"5s\"\n")
    expect HostConfigError:
      discard daemon.reloadHostConfig()
    check daemon.config.admissionOrder == @[akFairShare, akArrival]
    check daemon.config.admissionMaxWaitMillis == 30_000'i64
    check daemon.hostConfigReloads == 0'u64

suite "runquota config set for [admission]":
  test "values are written in the daemon's spelling and read back":
    let root = scratch("set")
    let path = root / "runquotad.toml"
    var changed = false
    var text = editHostConfig(path, "admission.order",
      "starvation, fair-share,arrival", unset = false, changed)
    check changed
    check "order = [\"starvation\", \"fair-share\", \"arrival\"]" in text
    writeFile(path, text)
    text = editHostConfig(path, "admission.max-wait", "90s", unset = false,
      changed)
    writeFile(path, text)
    text = editHostConfig(path, "admission.share-between-users", "none",
      unset = false, changed)
    writeFile(path, text)
    let host = readHostConfig(path)
    check host.admissionOrder == some(@["starvation", "fair-share", "arrival"])
    check host.admissionMaxWaitMillis == some(90_000'i64)
    check host.shareBetweenUsers == some("none")
    # The template's other lines survive the edits.
    check "# compile = 8" in text
    text = editHostConfig(path, "admission.order", "", unset = true, changed)
    check changed
    check "order =" notin text

  test "a value the reader would refuse is never written":
    let root = scratch("refuse")
    let path = root / "runquotad.toml"
    var changed = false
    for (key, value) in [("admission.order", "starvation,starvation"),
        ("admission.order", "fairshare"), ("admission.max-wait", "soon"),
        ("admission.share-between-users", "\"drf\""),
        ("admission.unknown", "1")]:
      expect HostConfigError:
        discard editHostConfig(path, key, value, unset = false, changed)
    check not fileExists(path)

suite "[admission] load-limit":
  # The host-load ceiling's multiple of the logical processors. Mutations:
  # accepting a value outside 0.1..1000 or a spelling the Nix module cannot
  # write, reading "off" as a number, keeping the last file's limit after a
  # reload drops the key, or leaving the key out of `config set`.
  test "a decimal from 0.1 to 1000, or off; anything else refused":
    check parsed("[admission]\nload-limit = \"3\"\n").loadLimit == some(3.0)
    check parsed("[admission]\nload-limit = \"1.25\"\n").loadLimit ==
      some(1.25)
    check parsed("[admission]\nload-limit = \"0.1\"\n").loadLimit ==
      some(0.1)
    check parsed("[admission]\nload-limit = \"1000\"\n").loadLimit ==
      some(1000.0)
    check parsed("[admission]\nload-limit = \"off\"\n").loadLimit ==
      some(LoadLimitOff)
    check parsed("[admission]\n").loadLimit.isNone
    for bad in ["\"0\"", "\"0.05\"", "\"1000.5\"", "\"-1\"", "\"1e2\"",
        "\"inf\"", "\"none\"", "\"\"", "1.5"]:
      let message = refusal("[admission]\nload-limit = " & bad & "\n")
      check message.len > 0
      if bad.startsWith("\""):
        check "load-limit must be" in message
    check $parseHostConfigKey("admission.load-limit") == "admission.load-limit"

  test "put in force with its default, and a reload takes it back":
    let root = scratch("load-limit")
    var daemon = testDaemon(root)
    check daemon.config.loadLimit == DefaultLoadLimit
    check DefaultLoadLimit == 1.5
    writeFile(root / "runquotad.toml", Head & "[admission]\n" &
      "load-limit = \"3\"\n")
    discard daemon.reloadHostConfig()
    check daemon.config.loadLimit == 3.0
    writeFile(root / "runquotad.toml", Head & "[admission]\n" &
      "load-limit = \"off\"\n")
    discard daemon.reloadHostConfig()
    check daemon.config.loadLimit == LoadLimitOff
    writeFile(root / "runquotad.toml", Head)
    discard daemon.reloadHostConfig()
    check daemon.config.loadLimit == DefaultLoadLimit
    # A reload that does not parse leaves the limit in force.
    writeFile(root / "runquotad.toml", Head & "[admission]\n" &
      "load-limit = \"2\"\n")
    discard daemon.reloadHostConfig()
    writeFile(root / "runquotad.toml", Head & "[admission]\n" &
      "load-limit = \"lots\"\n")
    expect HostConfigError:
      discard daemon.reloadHostConfig()
    check daemon.config.loadLimit == 2.0

  test "runquota config set writes it and refuses what the reader would":
    let root = scratch("load-limit-set")
    let path = root / "runquotad.toml"
    var changed = false
    var text = editHostConfig(path, "admission.load-limit", "3",
      unset = false, changed)
    check changed
    check "load-limit = \"3\"" in text
    writeFile(path, text)
    check readHostConfig(path).loadLimit == some(3.0)
    text = editHostConfig(path, "admission.load-limit", "off", unset = false,
      changed)
    writeFile(path, text)
    check readHostConfig(path).loadLimit == some(LoadLimitOff)
    for value in ["0", "2000", "high"]:
      expect HostConfigError:
        discard editHostConfig(path, "admission.load-limit", value,
          unset = false, changed)

suite "[enforcement] cgroups":
  # Read by RunQuota's launchers, which place the trees they start in cgroups
  # only when it is "on" (or when RUNQUOTA_CGROUP_ROOT names a root); the
  # daemon validates it with the rest of the file. Mutation: accepting any
  # other value, or defaulting an absent key to on.
  test "on, off, absent, and everything else refused":
    check parseHostConfig("[enforcement]\ncgroups = \"on\"\n",
      "test.toml").enforcementCgroups == some(true)
    check parseHostConfig("[enforcement]\ncgroups = \"off\"\n",
      "test.toml").enforcementCgroups == some(false)
    check parseHostConfig("", "test.toml").enforcementCgroups.isNone
    check parseHostConfig("", "test.toml").enforcementCgroups.get(false) == false
    for (text, needle) in [
        ("[enforcement]\ncgroups = \"yes\"\n",
            "cgroups must be \"on\" or \"off\""),
        ("[enforcement]\ncgroups = on\n", "double-quoted"),
        ("[enforcement]\ncpu = \"on\"\n",
            "unknown key `cpu` in [enforcement]")]:
      let message = refusal(text)
      check needle in message
      if needle notin message:
        echo "  for ", text.escape, ": ", message

  test "runquota config set writes it and refuses anything but on or off":
    let root = scratch("enforcement")
    let path = root / "runquotad.toml"
    var changed = false
    let text = editHostConfig(path, "enforcement.cgroups", "on",
      unset = false, changed)
    check changed
    check "[enforcement]\ncgroups = \"on\"" in text
    writeFile(path, text)
    check readHostConfig(path).enforcementCgroups == some(true)
    for value in ["yes", "1", "\"on\""]:
      expect HostConfigError:
        discard editHostConfig(path, "enforcement.cgroups", value,
          unset = false, changed)
    expect HostConfigError:
      discard editHostConfig(path, "enforcement.memory", "on", unset = false,
        changed)

suite "[enforcement] job-priority":
  # Read by RunQuota's Windows launchers, which force each leased tree's Job
  # Object to its group's priority class only when it is "on" (or when
  # RUNQUOTA_JOB_PRIORITY names on); the daemon validates it with the rest of
  # the file. Mutation: accepting any other value, or defaulting absent to on.
  test "on, off, absent, and everything else refused":
    check parseHostConfig("[enforcement]\njob-priority = \"on\"\n",
      "test.toml").enforcementJobPriority == some(true)
    check parseHostConfig("[enforcement]\njob-priority = \"off\"\n",
      "test.toml").enforcementJobPriority == some(false)
    check parseHostConfig("", "test.toml").enforcementJobPriority.isNone
    check parseHostConfig("", "test.toml").enforcementJobPriority.get(false) == false
    for (text, needle) in [
        ("[enforcement]\njob-priority = \"yes\"\n",
         "job-priority must be \"on\" or \"off\""),
        ("[enforcement]\njob-priority = on\n", "double-quoted"),
        ("[enforcement]\nweight = \"on\"\n",
            "unknown key `weight` in [enforcement]")]:
      let message = refusal(text)
      check needle in message
      if needle notin message:
        echo "  for ", text.escape, ": ", message

  test "cgroups and job-priority coexist in [enforcement]":
    let config = parseHostConfig(
      "[enforcement]\ncgroups = \"off\"\njob-priority = \"on\"\n", "test.toml")
    check config.enforcementCgroups == some(false)
    check config.enforcementJobPriority == some(true)

  test "runquota config set writes it and refuses anything but on or off":
    let root = scratch("enforcement-jobpriority")
    let path = root / "runquotad.toml"
    var changed = false
    let text = editHostConfig(path, "enforcement.job-priority", "on",
      unset = false, changed)
    check changed
    check "[enforcement]\njob-priority = \"on\"" in text
    writeFile(path, text)
    check readHostConfig(path).enforcementJobPriority == some(true)
    for value in ["yes", "1", "\"on\""]:
      expect HostConfigError:
        discard editHostConfig(path, "enforcement.job-priority", value,
          unset = false, changed)

suite "[enforcement] qos":
  # Read by RunQuota's macOS launchers, which apply each leased tree's
  # priority policy (the background policy for a reclaimed tree and for a
  # `low` group's tree) only when it is "on" (or when RUNQUOTA_QOS names
  # on); the daemon validates it with the rest of the file. Mutation:
  # accepting any other value, or defaulting absent to on.
  test "on, off, absent, and everything else refused":
    check parseHostConfig("[enforcement]\nqos = \"on\"\n",
      "test.toml").enforcementQos == some(true)
    check parseHostConfig("[enforcement]\nqos = \"off\"\n",
      "test.toml").enforcementQos == some(false)
    check parseHostConfig("", "test.toml").enforcementQos.isNone
    check parseHostConfig("", "test.toml").enforcementQos.get(false) == false
    for (text, needle) in [
        ("[enforcement]\nqos = \"yes\"\n", "qos must be \"on\" or \"off\""),
        ("[enforcement]\nqos = on\n", "double-quoted"),
        ("[enforcement]\nweight = \"on\"\n",
            "unknown key `weight` in [enforcement]")]:
      let message = refusal(text)
      check needle in message
      if needle notin message:
        echo "  for ", text.escape, ": ", message

  test "the three switches coexist in [enforcement]":
    let config = parseHostConfig(
      "[enforcement]\ncgroups = \"off\"\njob-priority = \"off\"\nqos = \"on\"\n",
      "test.toml")
    check config.enforcementCgroups == some(false)
    check config.enforcementJobPriority == some(false)
    check config.enforcementQos == some(true)

  test "the launcher's reader: on, off, absent file, unreadable file":
    let root = scratch("enforcement-qos-reader")
    let path = root / "runquotad.toml"
    var problem = "stale"
    check enforcementQosOn(problem, path) == false # no file: off
    check problem == ""
    writeFile(path, "[enforcement]\nqos = \"on\"\n")
    check enforcementQosOn(problem, path) == true
    check problem == ""
    writeFile(path, "[enforcement]\nqos = \"maybe\"\n")
    check enforcementQosOn(problem, path) == false # refused: off, says why
    check "qos must be" in problem

  test "runquota config set writes it and refuses anything but on or off":
    let root = scratch("enforcement-qos")
    let path = root / "runquotad.toml"
    var changed = false
    let text = editHostConfig(path, "enforcement.qos", "on",
      unset = false, changed)
    check changed
    check "[enforcement]\nqos = \"on\"" in text
    writeFile(path, text)
    check readHostConfig(path).enforcementQos == some(true)
    for value in ["yes", "1", "\"on\""]:
      expect HostConfigError:
        discard editHostConfig(path, "enforcement.qos", value,
          unset = false, changed)

for root in scratchRoots:
  removeDir(root)
