## A step names its lane: `runquota run --lane NAME`.
##
## What a lane is and how admission orders lanes (the CLI guide's `run`
## table, `--lane`, and the session-group rules it builds on):
##
## * A lane is a session group named for a line of work. `runquota run --lane
##   NAME` registers the step's session in group NAME, in place of an
##   inherited `RUNQUOTA_SESSION`, and gives the command
##   `RUNQUOTA_SESSION=NAME`, so the clients the step starts join the same
##   lane.
## * Agents set a lane's priority: through `RUNQUOTA_SESSION_PRIORITY` when the
##   lane is created, and `runquota session set NAME --priority` at any time
##   after, with no deploy. Nothing on the host assigns it.
## * Admission orders lanes by tier (the group priority), then by arrival
##   within a tier. A host that wants exactly that sets `admission.order =
##   [starvation, priority, arrival]`. The default order puts
##   `cache-deadline` between the two.
##
## WHY: a heavy step started as its own service unit (`systemd-run --user`,
## as `heavy-slot` steps are) inherits none of its agent's environment. On
## the fleet's hosts such steps all landed in the owner's `interactive` group
## (13 of 17 sessions on one host, 4 of 4 on another, 2026-12-18), where no
## agent's priority can reach them.
##
## Each case runs real `runquota run` steps against a real private
## `runquotad`. Each has a NEGATIVE CONTROL that shows the outcome comes from
## the lane, the priority or the configured order, and not from the fixture:
##
## * `lane_step_joins_its_lane_with_its_priority`: the step's session is in
##   the lane, at the priority it was created with, and its command sees
##   `RUNQUOTA_SESSION=<lane>`. Control: the same step without `--lane` is in
##   the group it inherited, and no group of the lane's name exists. Fails
##   if `--lane` is ignored, or not passed down to the command.
## * `bad_lane_is_refused_before_the_command_runs`: a name over the group
##   limit exits 2, names the problem, and runs nothing. Control: a valid
##   lane runs the same command.
## * `higher_tier_goes_before_an_earlier_lower_tier`: with the host full, a
##   bottom-tier lane (`low`) queues first and a top-tier lane (`urgent`)
##   after it; the top-tier one is granted first. Control: both lanes at one
##   tier, and the earlier is granted first. Fails if priority is not applied
##   to lanes.
## * `within_a_tier_arrival_decides`: two lanes of one tier, under the order
##   `[starvation, priority, arrival]`. The later one carries a cache
##   deadline and a name that sorts first; the earlier one is still granted
##   first. Control: the same two lanes under the default order, where the
##   deadline wins. So the order key, not name order or chance, decides.
## * `a_lanes_tier_changes_at_runtime`: two `--lane` steps wait, a `normal`
##   lane first and a `low` lane after it. While both wait, the `low` lane is
##   raised with `runquota session set <lane> --priority urgent`, the call a
##   coordinator makes at runtime with no restart or deploy, and the raised
##   lane is granted first at the next admission pass. Control: without the
##   change, the `normal` lane goes first.
##
## * `a_step_over_ssh_without_a_group_is_warned`: one line says that the step
##   joins `interactive`. Control: with a group, or without
##   `SSH_CONNECTION`, there is no such line.
## * `a_service_unit_is_its_own_group`: a step started as a real systemd
##   service, with no `RUNQUOTA_SESSION`, is in a group named after its unit
##   and its command sees that name. Control: the same service with the
##   variable set is in the group it names. Fails if the unit is not looked
##   up, or not passed down. SKIPPED, with the reason, where this user cannot
##   start a service.
##
## The four levels serve as tiers, top first: `urgent`, `high`, `normal`,
## `low`.
##
## The host is four CPU slots, and every waiter asks for all four
## (`--width 4`), so the grants are serial and the order in which the steps'
## commands append their names to one file IS the grant order. A blocker
## step holds the host until the test removes it, so the waiters queue
## behind it, in an order the test makes certain by waiting for each to show
## as queued in `runquota status --json`.
##
## NO MOCKS. The built `runquotad` runs on a private socket in a scratch
## `0700` directory (`tests/support/private_daemon_fixture`); the steps are
## the shipped `runquota` CLI; their commands are `/bin/sh` lines.

import ../support/reasoned_skip

when defined(posix):
  import std/[json, os, osproc, streams, strtabs, strutils, unittest]

  import runquota_client
  import runquota_core
  import runquota_core/unit_group
  import daemon_binary
  import private_daemon_fixture

  const
    SlotMilli = 1000
    HostSlots = 4
    MiB = 1024'u64 * 1024'u64
    GroupEnvKeys = [SessionGroupEnvVar, SessionPriorityEnvVar,
      SessionCacheTtlEnvVar, "RUNQUOTA_CLASS"]
    QueueBudgetMillis = 30_000
    StepBudgetMillis = 60_000
    FleetOrder = "order = [\"starvation\", \"priority\", \"arrival\"]\n"

  type
    Fixture = object
      root, socket: string
      env: StringTableRef
      daemon: Process

  proc startFixture(tag: string; admission = ""): Fixture =
    ## A private daemon with a four-slot CPU budget. `admission`, when given,
    ## is the body of the host file's `[admission]` table.
    result.root = scratchDir(tag)
    result.socket = result.root / "rq.sock"
    result.env = privateEnv(result.socket)
    for key in GroupEnvKeys:
      if result.env.hasKey(key): result.env.del(key)
    if admission.len > 0:
      writeFile(result.root / "host.toml",
        "schema = \"runquota.host-config.v1\"\n[admission]\n" & admission)
    let args = daemonArgs(result.root, result.socket,
      ["--cpu-milli", $(HostSlots * SlotMilli),
       "--memory-bytes", $(4096'u64 * MiB)])
    result.daemon = launchOwned(result.root, result.socket, result.env, args,
      what = "the private daemon")

  proc stopFixture(fixture: var Fixture) =
    stopOwned(fixture.daemon)

  proc statusJson(fixture: Fixture): JsonNode =
    let (code, output) = cli(fixture.env, ["status", "--json"])
    doAssert code == 0, "runquota status --json failed: " & output
    parseJson(output.strip().splitLines()[^1])

  proc groupNamed(status: JsonNode; name: string): JsonNode =
    for entry in status["session_groups"]:
      if entry["name"].getStr() == name:
        return entry
    nil

  proc stepEnv(fixture: Fixture;
               extra: openArray[(string, string)]): StringTableRef =
    result = newStringTable(modeCaseSensitive)
    for key, value in fixture.env: result[key] = value
    for (key, value) in extra: result[key] = value

  proc startStep(fixture: Fixture; runArgs: openArray[string]; script: string;
                 extra: openArray[(string, string)] = []): Process =
    ## `runquota run <runArgs> -- sh -c <script>`, started and left running;
    ## the caller waits for it with `finish`.
    var args = @["run"]
    for arg in runArgs: args.add(arg)
    args.add(["--", "/bin/sh", "-c", script])
    startProcess(cliPath(), workingDir = fixture.root,
      env = fixture.stepEnv(extra), args = args,
      options = {poStdErrToStdOut})

  proc finish(step: Process): tuple[code: int; output: string] =
    ## The step's exit status and output. A step still running at the end of
    ## the budget is killed and reads as a failure.
    let code = step.waitForExit(StepBudgetMillis)
    var output = ""
    try: output = step.outputStream.readAll()
    except IOError, OSError: discard
    if step.running:
      step.kill()
      discard step.waitForExit(5_000)
    step.close()
    checkpoint("step exit " & $code & ", output:\n" & output)
    (code, output)

  proc waitUntil(fixture: Fixture; what: string;
                 ready: proc (status: JsonNode): bool): bool =
    var waited = 0
    while waited < QueueBudgetMillis:
      if ready(fixture.statusJson()): return true
      sleep(50)
      waited += 50
    checkpoint("timed out waiting for " & what & "; last status: " &
      $fixture.statusJson())
    false

  proc queued(fixture: Fixture; lane: string): bool =
    ## True once `lane` has a request waiting in the daemon.
    fixture.waitUntil(lane & " queued", proc (status: JsonNode): bool =
      let row = status.groupNamed(lane)
      row != nil and row["queued_leases"].getInt() >= 1)

  proc holding(fixture: Fixture; lane: string): bool =
    fixture.waitUntil(lane & " holding the host", proc (
        status: JsonNode): bool =
      let row = status.groupNamed(lane)
      row != nil and row["held_cpu_milli"].getInt() == HostSlots * SlotMilli)

  proc releaseFile(fixture: Fixture): string = fixture.root / "release"

  proc startBlocker(fixture: Fixture): Process =
    ## A step that holds the whole host until `releaseFile` exists.
    fixture.startStep(["--width", $HostSlots, "--lane", "lane-blocker"],
      "while [ ! -e " & quoteShell(fixture.releaseFile) &
        " ]; do sleep 0.05; done")

  proc appendName(fixture: Fixture; name: string): string =
    ## A command line that appends `name` to the grant-order file.
    "echo " & name & " >> " & quoteShell(fixture.root / "order.txt")

  proc grantOrder(fixture: Fixture): seq[string] =
    let path = fixture.root / "order.txt"
    if fileExists(path): readFile(path).strip().splitLines() else: @[]

  proc raceTwoLanes(fixture: Fixture;
                    first: (string, seq[(string, string)]);
                    second: (string, seq[(string, string)]);
                    beforeRelease: proc () = nil): seq[string] =
    ## Fills the host with a blocker, queues lane `first` and then lane
    ## `second` (each a whole-host step that appends its lane's name to the
    ## grant-order file, with its own extra environment), runs
    ## `beforeRelease`, releases the blocker, and returns the order in which
    ## the two were granted.
    let blocker = fixture.startBlocker()
    check fixture.holding("lane-blocker")
    let a = fixture.startStep(["--width", $HostSlots, "--lane", first[0]],
      fixture.appendName(first[0]), first[1])
    check fixture.queued(first[0])
    let b = fixture.startStep(["--width", $HostSlots, "--lane", second[0]],
      fixture.appendName(second[0]), second[1])
    check fixture.queued(second[0])
    if beforeRelease != nil:
      beforeRelease()
    writeFile(fixture.releaseFile, "")
    check blocker.finish().code == 0
    check a.finish().code == 0
    check b.finish().code == 0
    fixture.grantOrder()

  suite "run_lane":
    test "lane_step_joins_its_lane_with_its_priority":
      var fixture = startFixture("rqlane1")
      defer: stopFixture(fixture)
      # The step inherits an agent's group and priority, as a step started
      # inside an agent session does; `--lane` must move it to the lane.
      let inherited = {SessionGroupEnvVar: "agent-window",
        SessionPriorityEnvVar: "high"}
      let seen = fixture.root / "seen"
      let lane = fixture.startStep(["--lane", "lane-sec"],
        "echo \"$" & SessionGroupEnvVar & "\" > " & quoteShell(seen) &
          "; while [ ! -e " & quoteShell(fixture.releaseFile) &
          " ]; do sleep 0.05; done", inherited)
      check fixture.waitUntil("the lane's group",
        proc (status: JsonNode): bool = status.groupNamed("lane-sec") != nil)
      let during = fixture.statusJson()
      let row = during.groupNamed("lane-sec")
      check row != nil and row["priority"].getStr() == "high"
      check during.groupNamed("agent-window") == nil
      writeFile(fixture.releaseFile, "")
      check lane.finish().code == 0
      check readFile(seen).strip() == "lane-sec"

      # NEGATIVE CONTROL: the same step without `--lane` stays in the group
      # it inherited, and no group of the lane's name is opened.
      removeFile(fixture.releaseFile)
      let plain = fixture.startStep([],
        "echo \"$" & SessionGroupEnvVar & "\" > " & quoteShell(seen) &
          "; while [ ! -e " & quoteShell(fixture.releaseFile) &
          " ]; do sleep 0.05; done", inherited)
      check fixture.waitUntil("the inherited group",
        proc (status: JsonNode): bool =
        status.groupNamed("agent-window") != nil)
      check fixture.statusJson().groupNamed("lane-sec") == nil
      writeFile(fixture.releaseFile, "")
      check plain.finish().code == 0
      check readFile(seen).strip() == "agent-window"

    test "bad_lane_is_refused_before_the_command_runs":
      var fixture = startFixture("rqlane2")
      defer: stopFixture(fixture)
      let marker = fixture.root / "ran"
      let tooLong = repeat('x', MaxSessionGroupBytes + 1)
      let refused = fixture.startStep(["--lane", tooLong],
        "touch " & quoteShell(marker)).finish()
      check refused.code == 2
      check "--lane" in refused.output
      check "at most " & $MaxSessionGroupBytes & " bytes" in refused.output
      check not fileExists(marker)
      # NEGATIVE CONTROL: a valid lane runs the same command.
      let ran = fixture.startStep(["--lane", "lane-ok"],
        "touch " & quoteShell(marker)).finish()
      check ran.code == 0
      check fileExists(marker)

    test "higher_tier_goes_before_an_earlier_lower_tier":
      block tiers:
        var fixture = startFixture("rqlane3", FleetOrder)
        defer: stopFixture(fixture)
        let order = fixture.raceTwoLanes(
          ("lane-low", @[(SessionPriorityEnvVar, "low")]),
          ("lane-high", @[(SessionPriorityEnvVar, "urgent")]))
        check order == @["lane-high", "lane-low"]
      block control:
        # NEGATIVE CONTROL: one tier, and the earlier lane goes first.
        var fixture = startFixture("rqlane3c", FleetOrder)
        defer: stopFixture(fixture)
        let order = fixture.raceTwoLanes(
          ("lane-low", @[(SessionPriorityEnvVar, "normal")]),
          ("lane-high", @[(SessionPriorityEnvVar, "normal")]))
        check order == @["lane-low", "lane-high"]

    test "within_a_tier_arrival_decides":
      # The later lane has a cache deadline and the name that sorts first.
      let earlier = ("lane-z", @[(SessionPriorityEnvVar, "normal")])
      let later = ("lane-a", @[(SessionPriorityEnvVar, "normal"),
        (SessionCacheTtlEnvVar, "60")])
      block fleetOrder:
        var fixture = startFixture("rqlane4", FleetOrder)
        defer: stopFixture(fixture)
        check fixture.raceTwoLanes(earlier, later) == @["lane-z", "lane-a"]
      block control:
        # NEGATIVE CONTROL: under the default order the deadline goes first.
        var fixture = startFixture("rqlane4c")
        defer: stopFixture(fixture)
        check fixture.raceTwoLanes(earlier, later) == @["lane-a", "lane-z"]

    test "a_lanes_tier_changes_at_runtime":
      block raised:
        var fixture = startFixture("rqlane5", FleetOrder)
        defer: stopFixture(fixture)
        let env = fixture.env
        let order = fixture.raceTwoLanes(
          ("lane-normal", @[(SessionPriorityEnvVar, "normal")]),
          ("lane-raised", @[(SessionPriorityEnvVar, "low")]),
          proc () =
            check fixture.statusJson().groupNamed("lane-raised")[
              "priority"].getStr() == "low"
            let (code, output) = cli(env,
              ["session", "set", "lane-raised", "--priority", "urgent"])
            checkpoint(output)
            check code == 0
            check fixture.statusJson().groupNamed("lane-raised")[
              "priority"].getStr() == "urgent")
        check order == @["lane-raised", "lane-normal"]
      block control:
        # NEGATIVE CONTROL: without the change the normal lane goes first.
        var fixture = startFixture("rqlane5c", FleetOrder)
        defer: stopFixture(fixture)
        let order = fixture.raceTwoLanes(
          ("lane-normal", @[(SessionPriorityEnvVar, "normal")]),
          ("lane-raised", @[(SessionPriorityEnvVar, "low")]))
        check order == @["lane-normal", "lane-raised"]

    test "a_step_over_ssh_without_a_group_is_warned":
      # A test run is often inside a service itself, whose group the step would
      # take: there it is started in a scope, which leaves the service.
      const Scope = "systemd-run --user --scope --quiet -- "
      let prefix = if unitSessionGroup().len > 0: Scope else: ""
      if prefix.len > 0 and execCmdEx(prefix & "true").exitCode != 0:
        skipBecause("this test runs in a service and " &
          "systemd-run --user --scope does not work here")
      else:
        var fixture = startFixture("rqlane7")
        defer: stopFixture(fixture)
        proc warned(extra: openArray[(string, string)]): bool =
          let (output, code) = execCmdEx(prefix & quoteShell(cliPath()) &
            " run -- true", env = fixture.stepEnv(extra),
            workingDir = fixture.root)
          checkpoint(output)
          check code == 0
          "names no session group" in output
        const ssh = ("SSH_CONNECTION", "192.0.2.1 1 192.0.2.2 22")
        check warned([ssh])
        check not warned([ssh, (SessionGroupEnvVar, "named")])
        check not warned([("SSH_CONNECTION", "")])

    test "a_service_unit_is_its_own_group":
      proc serviceProblem(): string =
        when defined(linux):
          if findExe("systemd-run").len == 0: return "no systemd-run on PATH"
          let (output, code) = execCmdEx(
            "systemd-run --user --quiet --wait --collect -- true")
          if code == 0: ""
          else: "systemd-run --user does not work here (exit " & $code &
            "): " & output.strip()
        else:
          "systemd services exist only on Linux"
      let problem = serviceProblem()
      if problem.len > 0:
        skipBecause(problem)
      else:
        var fixture = startFixture("rqlane6")
        defer: stopFixture(fixture)
        for named in [false, true]:
          let unit = "rq-unit-group-" & $getCurrentProcessId() & "-" & $named
          let seen = fixture.root / unit
          var args = @["--user", "--quiet", "--wait", "--collect",
            "--unit=" & unit, "--setenv=PATH=" & getEnv("PATH")]
          for key, value in fixture.env:
            if key.startsWith("RUNQUOTA_"):
              args.add("--setenv=" & key & "=" & value)
          if named: args.add("--setenv=" & SessionGroupEnvVar & "=named")
          # It applies to the unit's group as to any other.
          args.add("--setenv=" & SessionPriorityEnvVar & "=high")
          args.add(["--", cliPath(), "run", "--", "/bin/sh", "-c",
            "echo \"$" & SessionGroupEnvVar & "\" > " & quoteShell(seen) &
                "; " &
            quoteShell(cliPath()) & " status --json >> " & quoteShell(seen)])
          let (output, code) = execCmdEx(quoteShellCommand(@["systemd-run"] &
            args))
          checkpoint(output)
          check code == 0
          let want = if named: "named" else: unit & ".service"
          let lines = readFile(seen).strip().splitLines()
          check lines[0] == want
          let status = parseJson(lines[^1])
          let row = status.groupNamed(want)
          check row != nil
          if row != nil: check row["priority"].getStr() == "high"
          check status.groupNamed(InteractiveSessionGroup) == nil

else:
  platformUnavailable("t_run_lane", "Linux and macOS",
    "the cases drive /bin/sh steps against a private Unix-socket daemon; " &
    "the lane flag itself is platform-neutral")
