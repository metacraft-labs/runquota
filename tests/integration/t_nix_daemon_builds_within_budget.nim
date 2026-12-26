## `runquota nix-build-hook` end to end: a real `nix-daemon`, a real private
## `runquotad`, and real `nix-build` clients.
##
## WHAT IS UNDER TEST. Two `nix-build`s from two different session groups
## (`RUNQUOTA_SESSION`) each ask a `nix-daemon` for four derivations. Each
## derivation runs `NIX_BUILD_CORES` "compile processes" (the daemon's
## `cores = 2`), and each connection may run eight builds at once
## (`max-jobs = 8`), so without RunQuota sixteen processes would run
## together. The daemon's build hook is the shipped `runquota
## nix-build-hook`, and the private `runquotad` has a budget of four CPUs.
## The cases:
##
## * `builds_within_budget` -- at no moment do more than four compile
##   processes run, every derivation build is one lease in its requester's
##   group (four distinct derivations in each), each lease is as wide as the build's
##   `NIX_BUILD_CORES`, nothing lands in the group the nix-daemon's own
##   environment names, and the leases are all given back when the builds
##   end. Mutations that fail it: a hook that never takes a lease (always
##   `# decline`) runs up to sixteen at once with no grants; leasing one CPU
##   per build whatever its cores runs eight; reading the session group from
##   the hook's own environment instead of the requester's puts every lease
##   in `nix-daemon-env`; a holder that ignores its build's end (the locks
##   going free) keeps the first leases, and the later builds never start.
##   The leases are read from the builds' own records: each builder writes
##   the daemon's lease and session listings into the ledger while it runs
##   under its lease, and the case checks every lease in every record (its
##   own and any other) once the builds end.
## * `released_when_the_client_is_killed` -- a build's lease is given back
##   once its client is killed (the daemon then kills the build, drops its
##   locks and its worker exits). A holder that never gives its lease back
##   fails it.
## * `no_daemon_builds_unadmitted` -- with no `runquotad` at the hook's
##   endpoint the builds still succeed, and the client is told they ran
##   unadmitted. A hook that fails the build, or postpones forever, fails it.
## * `remote_and_local_builds_together` -- the daemon has a remote builder
##   (`builders`), and one client asks for four local derivations and two
##   for a platform only that builder has. The local ones are leased in the
##   requester's group and peak at exactly the budget; the foreign ones go
##   through the hook to the daemon's own `nix __build-remote` (the real
##   one: the hook runs the worker's executable) and take no lease; the
##   worker names the machine the hook relayed. On Linux they are built
##   there and the remote builder's log line reaches the client; on darwin
##   the stand-in machine refuses to build (below) and that refusal reaches
##   the client. A hook that declines what it cannot build (the hook
##   before remote builders were chained) fails it: Nix then reports that
##   it cannot build the foreign derivations.
##
## * `steady_remote_accepts_do_not_requeue_local_derivations` -- a budget
##   of one build, four local derivations and six foreign ones accepted one
##   at a time by a remote builder (a fake, justified in the case): each
##   local derivation keeps ONE lease request from its first try to its
##   grant, because the hook at each accept hands its queued holders to
##   the next. Without the handoff (the code before it, and the mutation
##   that switches it off) the waiting ones are requested again at every
##   accept: up to six lease rows each, and waits of 26-29 s instead of
##   6-10 s (a Linux workstation, 2026-11-29).
##
## THE STAND-IN REMOTE MACHINE, JUSTIFIED. No second machine is available
## to a test, so the remote builder is `ssh-ng://localhost`, which Nix runs
## without ssh (`fakeSSH`, `src/libstore/ssh.cc`; Nix's own
## `tests/functional/build-remote.sh` does the same), through a
## `remote-program` script that starts a real `nix-daemon --stdio` on a
## store of its own: the local store's store directory (paths can only be
## copied between stores that share it) with its own real directory,
## database and `nix.conf`, which adds the foreign platform to
## `extra-platforms`. Everything else is real Nix: the worker, `nix
## __build-remote`, its machine choice, the copying both ways and the
## remote daemon's build. Nix builds in such a store only inside its Linux
## sandbox (busybox as `/bin/sh`, so the foreign builder is an inline
## script), and not at all on darwin.
##
## THE COUNT IS EXACT, SO THERE IS NO SLACK. Every compile process adds one
## to a shared counter when it starts and takes one away when it ends, under
## `flock(1)`, and logs the value it left. The maximum logged value is the
## largest number that ran at once. A lease is given back up to ~400 ms after
## its build ends (`ProbeMillis * ReleaseMisses` plus a probe), which can only
## lower the count, never raise it; the bound is the budget itself.
##
## A POSITIVE CONTROL. The same builds with the hook disabled (`build-hook =`
## empty, no lease) must exceed the budget; otherwise the test could not tell
## a bounded daemon from an idle one.
##
## NO MOCKS. One deliberate impurity, justified: the private store is not
## sandboxed and its builder is the host's `/bin/sh`, with `sleep`, `cat` and
## `flock` from the host. An unprivileged `nix-daemon` cannot sandbox into
## `/nix/store`, and a private store directory holds none of Nix's own
## packages unless the test downloads them, which it must not. The builds
## exercise nothing that depends on the builder.
##
## ISOLATION. The `nix-daemon` runs as this user, on a socket and store under
## a fresh 0700 scratch directory, with a `nix.conf` of its own
## (`NIX_CONF_DIR`); the `runquotad` is private (`RUNQUOTA_ENDPOINT_SCOPE=
## private`). Only processes this file started are signalled, by their
## `Process`: the clients first (a failing case leaves none running; the
## daemon's worker for a client ends with it and kills its builds), then the
## two daemons. The scratch directory, store included, is removed at the
## end, whether the case passed or not. Each case also checks that no lease
## holder is left running, of those seen below its private nix-daemon while
## it built (read-only, `tests/support/process_listing`; nothing is
## signalled). They are looked for every 100 to 250 ms, so a holder that came
## and went between two looks, or whose hook ended before one, is not among
## them; a case that saw none at all is red.
##
## THE TOOLS ARE PREREQUISITES. `nix-daemon`, `nix-build` and `flock` must be
## on `PATH`; their absence fails the test rather than skipping it. (macOS
## ships no `flock(1)`; util-linux's builds there and is what was used.)
##
## Linux and darwin, like the hook's requester lookup and release probe. On
## darwin nothing in the case changes: the private daemon is unprivileged on
## both, which is why its hook, the watcher and the lease holder all run as
## this user and no privilege is dropped. The darwin-specific path that
## matters here is the release: the watcher reads the worker's descriptors,
## and a watcher that saw no lock would give every lease back at once (the
## budget is then exceeded); one that never saw the lock go free would keep
## the first leases and the later builds would never start.

when defined(linux) or defined(macosx):
  import std/[json, os, osproc, posix, streams, strtabs, strutils, tables,
    times, unittest]

  import daemon_binary
  import fake_remote_builder
  import private_daemon_fixture
  import process_listing

  # The steady-remote case's remote builder (see the header): this binary,
  # when the hook runs it as `$NIX_BIN_DIR/nix __build-remote`.
  runFakeRemoteBuilderIfAsked()

  const
    BudgetCpus = 4
    Cores = 2
    MaxJobs = 8
    Derivations = 4
    WorkerScript = """
export PATH="$toolPath"
step() {
  "$flock" "$ledger/lock" /bin/sh -c '
    n=$(cat "$1/count" 2>/dev/null || echo 0)
    n=$((n + $2))
    echo "$n" > "$1/count"
    echo "$3 $n $4" >> "$1/log"' step "$ledger" "$1" "$2" "$name"
}
# THE BUILD'S OWN RECORD OF ITS LEASE, when the case asks for one
# (`rqcli`): while this builder runs, the hook's holder holds the build's
# lease, so the daemon's lease and session listings taken HERE contain it.
# They are kept per derivation in the ledger and read after the builds.
if [ -n "$rqcli" ]; then
  RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_SOCKET="$rqsocket" \
    "$rqcli" leases --json > "$ledger/leases-$name.json" 2>&1
  RUNQUOTA_ENDPOINT_SCOPE=private RUNQUOTA_SOCKET="$rqsocket" \
    "$rqcli" sessions --json > "$ledger/sessions-$name.json" 2>&1
fi
i=0
while [ "$i" -lt "$NIX_BUILD_CORES" ]; do
  ( step 1 start; sleep "$seconds"; step -1 end ) &
  i=$((i + 1))
done
wait
echo "$NIX_BUILD_CORES" > "$out"
"""
    RemoteSystem = "rq-test-foreign"
      ## A platform only the stand-in remote machine builds.
    MixedExpression = """
{ tag, count, remoteCount, ledger, flock, script, toolPath, seconds }:
(builtins.genList (i: builtins.derivation {
  name = "w-${tag}-${toString i}";
  system = builtins.currentSystem;
  builder = "/bin/sh";
  args = [ script ];
  inherit ledger flock seconds toolPath;
}) (builtins.fromJSON count))
++
(builtins.genList (i: builtins.derivation {
  name = "r-${tag}-${toString i}";
  system = "rq-test-foreign";
  builder = "/bin/sh";
  args = [ "-c" "echo rq-remote-marker $name; echo $name > $out" ];
}) (builtins.fromJSON remoteCount))
"""
    WorkExpression = """
{ tag, count, ledger, flock, script, toolPath, seconds, rqcli ? "", rqsocket ? "" }:
builtins.genList (i: builtins.derivation {
  name = "w-${tag}-${toString i}";
  system = builtins.currentSystem;
  builder = "/bin/sh";
  args = [ script ];
  inherit ledger flock seconds toolPath rqcli rqsocket;
}) (builtins.fromJSON count)
"""

  type
    NixFixture = object
      root: string
      rqSocket: string
      rqDaemon: Process
      rqStarted: bool
      nixSocket: string
      nixDaemon: Process
      nixStarted: bool
      storeUri: string
      clientEnv: StringTableRef
      clients: seq[Process] ## Every nix-build this case started.
      holders: HolderWatch
        ## The holders seen below this case's nix-daemon while it built.
      recordLeases: bool
        ## Each build writes the daemon's lease and session listings, taken
        ## while it holds its lease, into the ledger (`recordedLeases`).

  proc tool(name: string): string =
    # Not resolved through symlinks: `nix-daemon` and `nix-build` are links
    # to `nix`, which dispatches on the name it was run as.
    result = findExe(name, followSymlinks = false)
    prerequisite result.len > 0, name & " is not on PATH (a prerequisite)"

  proc toolDir(): string =
    ## Where the builder finds `sleep` and `cat`.
    parentDir(tool("sleep"))

  proc writeNixConf(root: string; hook: bool; remote = false;
                    builders = "") =
    createDir(root / "conf")
    writeFile(root / "conf" / "nix.conf",
      "build-users-group =\n" &
      "sandbox = false\n" &
      "substituters =\n" &
      "max-jobs = " & $MaxJobs & "\n" &
      "cores = " & $Cores & "\n" &
      "build-poll-interval = 1\n" &
      "build-hook = " & (if hook: cliPath() & " nix-build-hook" else: "") &
      "\n" &
      (if remote: "builders = @" & root / "machines" & "\n"
        elif builders.len > 0: "builders = " & builders & "\n"
        else: ""))

  proc writeRemoteBuilder(root: string) =
    ## THE STAND-IN REMOTE MACHINE (see the header): `ssh-ng://localhost`,
    ## which Nix runs without ssh (`fakeSSH` in `src/libstore/ssh.cc`),
    ## through `remote-program`, a script that starts a `nix-daemon
    ## --stdio` on a store of its own: the same store directory (a remote
    ## store must have it, for paths to be copied) with its own real
    ## directory, database and `nix.conf`. That `nix.conf` lists
    ## `RemoteSystem` in `extra-platforms`, which the local one does not:
    ## the remote can build what this host cannot.
    createDir(root / "rconf")
    writeFile(root / "rconf" / "nix.conf",
      "build-users-group =\n" &
      "substituters =\n" &
      "max-jobs = 2\n" &
      "extra-platforms = " & RemoteSystem & "\n" &
      "build-hook =\n" &
      "builders =\n")
    writeFile(root / "remote.sh",
      "#!/bin/sh\n" &
      "export NIX_CONF_DIR=" & quoteShell(root / "rconf") & "\n" &
      "exec " & quoteShell(tool("nix-daemon")) & " \"$@\" --store " &
      quoteShell("local?store=" & root / "store" & "&real=" &
        root / "rreal" & "&state=" & root / "rstate" & "&log=" &
        root / "rlog") & "\n")
    setFilePermissions(root / "remote.sh",
      {fpUserRead, fpUserWrite, fpUserExec})
    createDir(root / "rreal")
    writeFile(root / "machines", "ssh-ng://localhost?remote-program=" &
      root / "remote.sh" & "&store=" & root / "store" & " " & RemoteSystem &
      " - 2 1 - -\n")

  proc startNix(fixture: var NixFixture; root: string; rqSocket: string;
                hook = true; remote = false; budgetCpus = BudgetCpus;
                daemonEnv: openArray[(string, string)] = [];
                builders = "") =
    ## A private runquotad (unless `rqSocket` is given: then the hook points
    ## at it whether or not anything listens) and a private nix-daemon whose
    ## build hook is the shipped CLI. Fills `fixture` as it goes, so a caller
    ## that registered `stopNix` first stops whatever started before a
    ## failure.
    fixture.root = root
    if rqSocket.len == 0:
      fixture.rqSocket = root / "rq.sock"
      let env = privateEnv(fixture.rqSocket)
      fixture.rqDaemon = startProcess(daemonPath(), env = env,
        args = daemonArgs(root, fixture.rqSocket,
          ["--cpu-milli", $(budgetCpus * 1000),
           "--memory-bytes", $(64'u64 * 1024 * 1024 * 1024)]),
        options = {poStdErrToStdOut})
      fixture.rqStarted = true
      prerequisite awaitSocket(fixture.rqDaemon, fixture.rqSocket),
        startupContext(fixture.rqDaemon, "the private runquotad did not bind")
    else:
      fixture.rqSocket = rqSocket
    writeNixConf(root, hook, remote, builders)
    if remote: writeRemoteBuilder(root)
    fixture.nixSocket = root / "nix.sock"
    let store = root / "store"
    # The store directory exists before any client names it: the darwin
    # client (Nix 2.35.2 on macOS) opens the `?store=` directory itself and
    # fails with "opening file ...: No such file or directory" when the
    # daemon has not created it yet. Linux clients do not, and the
    # directory is the one the daemon would create.
    createDir(store)
    fixture.storeUri = "unix://" & fixture.nixSocket & "?store=" & store
    var env = privateEnv(fixture.rqSocket)
    env["NIX_CONF_DIR"] = root / "conf"
    env["NIX_DAEMON_SOCKET_PATH"] = fixture.nixSocket
    # The daemon's OWN environment names a group. The leases must not land
    # in it: they belong to the requesters.
    env["RUNQUOTA_SESSION"] = "nix-daemon-env"
    # THE DAEMON'S STORE IS NAMED TWICE: ON ITS COMMAND LINE AND IN
    # `NIX_REMOTE`. From Nix 2.36.0 the daemon serves each connection with
    # a worker that is the daemon re-executed in `--stdio` mode
    # (https://github.com/NixOS/nix/pull/16659), and that worker does not
    # inherit the parent's `--store`: it opens the default store, so every
    # client of this private store failed with "path '<root>/store/...drv'
    # is not in the Nix store" before a single build ran (GitHub's hosted
    # ubuntu-24.04, whose installer brings 2.36.0; reproduced here with the
    # 2.36.0 release against 2.34.8). The environment is inherited by the
    # re-executed worker, and `NIX_REMOTE` is the default of the `store`
    # setting in every Nix this test supports, so it keeps the worker -- and
    # the build hook, which the worker hands its settings -- on this store
    # and off the host's.
    let daemonStore = "local?store=" & store & "&state=" & root / "state" &
      "&log=" & root / "log"
    env["NIX_REMOTE"] = daemonStore
    for (key, value) in daemonEnv: env[key] = value
    fixture.nixDaemon = startProcess(tool("nix-daemon"), env = env,
      args = ["--store", daemonStore], options = {poStdErrToStdOut})
    fixture.nixStarted = true
    prerequisite awaitSocket(fixture.nixDaemon, fixture.nixSocket),
      startupContext(fixture.nixDaemon, "the private nix-daemon did not bind")
    fixture.clientEnv = cleanEnvironment()
    fixture.clientEnv["NIX_CONF_DIR"] = root / "conf"
    createDir(root / "ledger")
    writeFile(root / "worker.sh", WorkerScript)
    writeFile(root / "work.nix", WorkExpression)
    writeFile(root / "mixed.nix", MixedExpression)

  proc stopNix(fixture: var NixFixture) =
    ## Never raises: it runs from `defer`.
    for client in fixture.clients:
      try:
        if client.running:
          client.kill()
          discard client.waitForExit(30_000)
        client.close()
      except CatchableError:
        discard
    fixture.clients = @[]
    if fixture.nixStarted: stopOwned(fixture.nixDaemon)
    if fixture.rqStarted: stopOwned(fixture.rqDaemon)
    fixture.nixStarted = false
    fixture.rqStarted = false

  proc rqEnv(fixture: NixFixture): StringTableRef =
    privateEnv(fixture.rqSocket)

  proc noteHolders(fixture: var NixFixture) =
    fixture.holders.noteHoldersBelow(fixture.nixDaemon.processID)

  proc statusJson(fixture: NixFixture): JsonNode =
    let (code, text) = cli(fixture.rqEnv)
    prerequisite code == 0, "runquota status failed: " & text
    parseJson(text)

  proc leasesJson(fixture: NixFixture): JsonNode =
    let (code, text) = cli(fixture.rqEnv, ["leases", "--json"])
    prerequisite code == 0, "runquota leases failed: " & text
    parseJson(text)

  proc group(status: JsonNode; name: string): JsonNode =
    for row in status["session_groups"]:
      if row["name"].getStr() == name: return row
    for row in status["capacity"]["groups"]:
      if row["name"].getStr() == name: return row
    nil

  type SeenLease = object
    id: int
    group: string
    label: string
    cpuMilli: int

  proc sampleLeases(fixture: NixFixture; seen: var seq[SeenLease]) =
    ## Every live lease, with the session group of the session that holds
    ## it (`leases --json` names the session, `sessions --json` its group).
    ## A build holds its lease for at least its 1.5 s, so a 250 ms sample
    ## sees every one.
    var groups: seq[(int, string)] = @[]
    let (code, text) = cli(fixture.rqEnv, ["sessions", "--json"])
    prerequisite code == 0, "runquota sessions failed: " & text
    for session in parseJson(text)["sessions"]:
      groups.add((session["id"].getInt(), session["session_group"].getStr()))
    for lease in fixture.leasesJson()["leases"]:
      if lease["state"].getStr() notin ["granted", "starting", "running"]:
        continue
      let id = lease["id"].getInt()
      var known = false
      for entry in seen:
        if entry.id == id: known = true
      if known: continue
      var group = "?"
      for (sessionId, name) in groups:
        if sessionId == lease["session_id"].getInt(): group = name
      if group == "?":
        # Its session registered after `sessions --json` answered (the two
        # queries are not one snapshot; seen on darwin, where a CLI call is
        # slower). The lease lives at least 1.5 s, so a later sample
        # records it with its group.
        continue
      seen.add(SeenLease(id: id, group: group,
        label: lease["label"].getStr(),
        cpuMilli: lease["resources"]["cpu_milli"].getInt()))

  proc recordedLeases(root: string):
      tuple[leases: seq[SeenLease]; withoutOwnLease: seq[string]] =
    ## EVERY lease in every build's record, once each: each build wrote the
    ## daemon's whole lease and session listings while it held its own lease
    ## (`rqcli` in the worker script), and every live lease in any of them is
    ## returned -- the build's own and any other, a stray one included, so
    ## the case's "none anywhere else" check sees all of them. Deduplicated
    ## by lease id across the records. A lease's group is the session group
    ## of the session holding it; the two listings are separate queries, so
    ## a record may miss the session of ANOTHER build's lease that ended in
    ## between, and the group recorded by any record that knows it is kept
    ## (each build's own lease is live through both of its queries, so its
    ## own record always knows its group).
    ##
    ## `withoutOwnLease` names every build whose record does not hold that
    ## build's own lease (or is unreadable): the case requires it empty.
    ##
    ## DURABLE, unlike a listing polled while the builds run: a 250 ms poll
    ## of live leases missed six of eight on GitHub's hosted runner, where
    ## each `runquota` call waited for a free connection worker.
    for kind, path in walkDir(root / "ledger"):
      let file = extractFilename(path)
      if kind != pcFile or not file.startsWith("leases-") or
          not file.endsWith(".json"):
        continue
      let name = file["leases-".len ..< file.len - ".json".len]
      var groups: seq[(int, string)] = @[]
      var leases: JsonNode
      try:
        for session in parseFile(root / "ledger" / ("sessions-" & name &
            ".json"))["sessions"]:
          groups.add((session["id"].getInt(),
            session["session_group"].getStr()))
        leases = parseFile(path)["leases"]
      except CatchableError as error:
        checkpoint "build " & name & " left no readable lease record: " &
          error.msg
        result.withoutOwnLease.add(name)
        continue
      var ownSeen = false
      for lease in leases:
        if lease["state"].getStr() notin ["granted", "starting", "running"]:
          continue
        let id = lease["id"].getInt()
        let label = lease["label"].getStr()
        if label.endsWith("-" & name & ".drv"): ownSeen = true
        var group = "?"
        for (sessionId, groupName) in groups:
          if sessionId == lease["session_id"].getInt(): group = groupName
        var known = -1
        for at, entry in result.leases:
          if entry.id == id: known = at
        if known < 0:
          result.leases.add(SeenLease(id: id, group: group, label: label,
            cpuMilli: lease["resources"]["cpu_milli"].getInt()))
        elif result.leases[known].group == "?":
          result.leases[known].group = group
      if not ownSeen:
        result.withoutOwnLease.add(name)

  proc startBuild(fixture: var NixFixture; tag, group: string; count: int;
                  seconds: string): Process =
    var env = newStringTable(modeCaseSensitive)
    for key, value in fixture.clientEnv: env[key] = value
    if group.len > 0: env["RUNQUOTA_SESSION"] = group
    result = startProcess(tool("nix-build"), workingDir = fixture.root,
        env = env,
      args = ["--store", fixture.storeUri, fixture.root / "work.nix",
        "--argstr", "tag", tag, "--argstr", "count", $count,
        "--argstr", "ledger", fixture.root / "ledger",
        "--argstr", "flock", tool("flock"),
        "--argstr", "script", fixture.root / "worker.sh",
        "--argstr", "toolPath", toolDir(),
        "--argstr", "seconds", seconds,
        "--argstr", "rqcli", (if fixture.recordLeases: cliPath() else: ""),
        "--argstr", "rqsocket", fixture.rqSocket, "--no-out-link",
        # Talkative: the hook says whose leases they are and how it knows.
      "-v"],
      options = {poStdErrToStdOut})
    fixture.clients.add(result)

  proc finish(build: Process; seconds: int): tuple[code: int; output: string] =
    ## Waits for a client; `stopNix` closes it (and kills it first if it is
    ## still running when the case ends).
    let code = build.waitForExit(seconds * 1000)
    if build.running:
      return (-1, "still running after " & $seconds & " s")
    (code, build.outputStream.readAll())

  type Ledger = object
    peak: int
    starts: int
    ends: int

  proc readLedger(root: string): Ledger =
    if not fileExists(root / "ledger" / "log"): return
    for line in readFile(root / "ledger" / "log").splitLines():
      let fields = line.splitWhitespace()
      if fields.len < 2: continue
      if fields[0] == "start": inc result.starts
      elif fields[0] == "end": inc result.ends
      result.peak = max(result.peak, parseInt(fields[1]))

  proc removeScratch(root: string) =
    ## The store's files are read-only, as Nix leaves them.
    if root.len == 0 or not dirExists(root): return
    discard execCmd("chmod -R u+w " & quoteShell(root))
    removeDir(root)

  proc twoSessions(fixture: var NixFixture; tag: string): seq[tuple[code: int;
      output: string]] =
    let a = fixture.startBuild(tag & "a", "nixs-a", Derivations, "1.5")
    let b = fixture.startBuild(tag & "b", "nixs-b", Derivations, "1.5")
    @[a.finish(300), b.finish(300)]

  suite "nix-daemon builds take RunQuota leases":
    test "positive_control_without_the_hook_exceeds_the_budget":
      let root = scratchDir("rqnix")
      var fixture: NixFixture
      defer:
        fixture.stopNix()
        removeScratch(root)
      fixture.startNix(root, "", hook = false)
      for result in fixture.twoSessions("c"):
        check result.code == 0
        if result.code != 0: echo result.output
      let ledger = readLedger(root)
      check ledger.starts == 2 * Derivations * Cores
      # Sixteen could run at once; anything above the budget shows the
      # unbounded daemon this test exists to bound.
      check ledger.peak > BudgetCpus
      echo "without the hook: peak ", ledger.peak, " compile processes"

    test "builds_within_budget":
      let root = scratchDir("rqnix")
      var fixture: NixFixture
      defer:
        fixture.stopNix()
        removeScratch(root)
      fixture.startNix(root, "")
      fixture.recordLeases = true
      let a = fixture.startBuild("a", "nixs-a", Derivations, "1.5")
      let b = fixture.startBuild("b", "nixs-b", Derivations, "1.5")
      # Bounds: the eight builds take about 4 rounds of 1.5 s plus up to a
      # poll interval (1 s) each to be admitted, ~10 s on a quiet host; 60 s
      # leaves room for a loaded one while a hook that never gives a lease
      # back (the later builds then wait forever) fails here, not at the
      # runner's timeout.
      for _ in 0 ..< 240:
        if not a.running and not b.running: break
        fixture.noteHolders()
        sleep(250)
      let ra = a.finish(30)
      let rb = b.finish(30)
      check ra.code == 0
      check rb.code == 0
      for line in (ra.output & "\n" & rb.output).splitLines():
        if line.startsWith("runquota:"): echo line
      if ra.code != 0: echo ra.output
      if rb.code != 0: echo rb.output
      let ledger = readLedger(root)
      check ledger.starts == 2 * Derivations * Cores
      check ledger.ends == ledger.starts
      check ledger.peak <= BudgetCpus
      # The budget was used, not merely respected by builds that ran alone.
      check ledger.peak == BudgetCpus
      echo "with the hook: peak ", ledger.peak, " compile processes"
      # Each derivation build was one lease in its requester's group: four
      # distinct derivations in each, none anywhere else -- as wide as its
      # cores and labelled with its derivation. Read from the builds' own
      # records (`recordedLeases`): every lease any build saw while it ran,
      # so a lease that is not a build's fails the case below.
      let (seen, withoutOwnLease) = recordedLeases(root)
      # Every build recorded the lease it ran under.
      if withoutOwnLease.len > 0:
        checkpoint "builds whose record lacks their own lease: " &
          $withoutOwnLease
      check withoutOwnLease.len == 0
      var drvsA, drvsB: seq[string] = @[]
      for lease in seen:
        check lease.cpuMilli == Cores * 1000
        check lease.label.startsWith("nix ") and lease.label.endsWith(".drv")
        if lease.label.contains("-w-a-"):
          check lease.group == "nixs-a"
          if lease.label notin drvsA: drvsA.add(lease.label)
        elif lease.label.contains("-w-b-"):
          check lease.group == "nixs-b"
          if lease.label notin drvsB: drvsB.add(lease.label)
        else:
          checkpoint("unexpected lease " & lease.label)
          fail()
      check seen.len == 2 * Derivations
      check drvsA.len == Derivations
      check drvsB.len == Derivations
      var status = fixture.statusJson()
      check status.group("nix-daemon-env") == nil
      # And every lease was given back.
      var heldAfter = -1
      for _ in 0 ..< 40:
        status = fixture.statusJson()
        heldAfter = status["capacity"]["host"]["cpu_granted_milli"].getInt()
        if heldAfter == 0: break
        sleep(250)
      check heldAfter == 0
      check noHoldersLeft(fixture.holders)

    test "released_when_the_client_is_killed":
      let root = scratchDir("rqnix")
      var fixture: NixFixture
      defer:
        fixture.stopNix()
        removeScratch(root)
      fixture.startNix(root, "")
      var build = fixture.startBuild("k", "nixs-k", 1, "60")
      var held = 0
      for _ in 0 ..< 120:
        sleep(250)
        held = fixture.statusJson()["capacity"]["host"][
          "cpu_granted_milli"].getInt()
        fixture.noteHolders()
        if held > 0 or not build.running: break
      check held == Cores * 1000
      # The client this test started, by its own Process.
      build.kill()
      discard build.waitForExit(30_000)
      var after = -1
      let deadline = epochTime() + 15.0
      while epochTime() < deadline:
        after = fixture.statusJson()["capacity"]["host"][
          "cpu_granted_milli"].getInt()
        if after == 0: break
        sleep(250)
      check after == 0
      check noHoldersLeft(fixture.holders)

    test "no_daemon_builds_unadmitted":
      let root = scratchDir("rqnix")
      var fixture: NixFixture
      defer:
        fixture.stopNix()
        removeScratch(root)
      fixture.startNix(root, root / "nothing-listens.sock")
      let (code, output) = fixture.startBuild("n", "nixs-n", 2, "0.2").finish(120)
      check code == 0
      check "unadmitted" in output
      if code != 0 or "unadmitted" notin output: echo output
      check readLedger(root).starts == 2 * Cores

    test "remote_and_local_builds_together":
      # One client asks for four local derivations and two that only the
      # stand-in remote machine can build. The local ones take leases and
      # stay within the budget; the foreign ones go through the hook to
      # the daemon's own `nix __build-remote`, take no lease, and are
      # built there, their log relayed to the client.
      let root = scratchDir("rqnix")
      var fixture: NixFixture
      defer:
        fixture.stopNix()
        removeScratch(root)
      fixture.startNix(root, "", remote = true)
      var env = newStringTable(modeCaseSensitive)
      for key, value in fixture.clientEnv: env[key] = value
      env["RUNQUOTA_SESSION"] = "nixs-m"
      let build = startProcess(tool("nix-build"), workingDir = root,
        env = env,
        args = ["--store", fixture.storeUri, root / "mixed.nix",
          "--argstr", "tag", "m", "--argstr", "count", $Derivations,
          "--argstr", "remoteCount", "2",
          "--argstr", "ledger", root / "ledger",
          "--argstr", "flock", tool("flock"),
          "--argstr", "script", root / "worker.sh",
          "--argstr", "toolPath", toolDir(),
          "--argstr", "seconds", "1.5", "--no-out-link", "--keep-going",
          "-v"],
        options = {poStdErrToStdOut})
      fixture.clients.add(build)
      var seen: seq[SeenLease] = @[]
      for _ in 0 ..< 240:
        fixture.sampleLeases(seen)
        fixture.noteHolders()
        if not build.running: break
        sleep(250)
      let (code, output) = build.finish(30)
      for line in output.splitLines():
        if line.startsWith("runquota:") or "rq-remote-marker" in line or
            "ssh-ng://localhost" in line or "diverted store" in line:
          echo line
      # The local builds: within the budget, and the budget used.
      let ledger = readLedger(root)
      check ledger.starts == Derivations * Cores
      check ledger.ends == ledger.starts
      check ledger.peak <= BudgetCpus
      check ledger.peak == BudgetCpus
      # Leases for the local derivations only, in the requester's group.
      var local: seq[string] = @[]
      for lease in seen:
        check "-r-m-" notin lease.label
        if "-w-m-" in lease.label:
          check lease.group == "nixs-m"
          if lease.label notin local: local.add(lease.label)
      check local.len == Derivations
      # The foreign ones went to the remote machine: the worker names the
      # machine the hook relayed from `nix __build-remote`'s `# accept`.
      check "on 'ssh-ng://localhost" in output
      when defined(linux):
        # Built there: the remote builder's own log line reached the
        # client, and every derivation was built.
        check code == 0
        check "rq-remote-marker r-m-0" in output
        check "rq-remote-marker r-m-1" in output
      else:
        # Darwin refuses to build in a store whose real directory is not
        # its store directory ("building using a diverted store is not
        # supported on this platform"), which the stand-in machine needs.
        # The relay is still the whole conversation: the remote machine's
        # refusal reaches the client, and the local builds succeed.
        check code != 0
        check "diverted store" in output
      if code != 0 and defined(linux): echo output
      var heldAfter = -1
      for _ in 0 ..< 40:
        heldAfter = fixture.statusJson()["capacity"]["host"][
          "cpu_granted_milli"].getInt()
        if heldAfter == 0: break
        sleep(250)
      check heldAfter == 0
      check noHoldersLeft(fixture.holders)

    test "steady_remote_accepts_do_not_requeue_local_derivations":
      # A connection's local derivations wait in a contended queue (a
      # budget of one build) while its foreign ones are accepted by a
      # remote builder one after another (one slot, each held 3 s), so the
      # worker starts a new hook at every accept. Each queued local
      # derivation must keep ONE lease request from first try to grant:
      # the hook at each accept hands its queued holders to the next.
      # Without the handoff each accept ends them and the next hook requests
      # again: a new lease row, a new starvation clock, the back of the
      # group's queue.
      #
      # THE REMOTE BUILDER IS A FAKE, JUSTIFIED: this binary, run by the
      # hook as `$NIX_BIN_DIR/nix __build-remote` (`tests/support/
      # fake_remote_builder.nim`, action `slot-accept`). The case needs a
      # STEADY stream of accepts over many seconds, one at a time, on both
      # platforms; the ssh-ng stand-in cannot build on darwin at all and
      # its builds are too short to overlap the next hook. The fake takes a
      # one-slot lock as `build-remote` takes a machine's slot, postpones
      # while it is held, accepts, holds the build 3 s and fails it (the
      # foreign derivations fail; `--keep-going` builds the rest). Everything
      # the case measures -- the hooks, their holders, the worker and
      # runquotad -- is real.
      let root = scratchDir("rqnix")
      var fixture: NixFixture
      defer:
        fixture.stopNix()
        removeScratch(root)
      createDir(root / "bin")
      createSymlink(getAppFilename(), root / "bin" / "nix")
      fixture.startNix(root, "", budgetCpus = Cores,
        builders = "ssh-ng://rq-fake " & RemoteSystem,
        daemonEnv = [("NIX_BIN_DIR", root / "bin"),
          (FakeAllVar, "slot-accept"), (FakeSlotVar, root / "slot"),
          ("RQTEST_FAKE_HOLD_MILLIS", "3000"),
          (FakeLogVar, root / "remote.log"), ("TMPDIR", root)])
      var env = newStringTable(modeCaseSensitive)
      for key, value in fixture.clientEnv: env[key] = value
      env["RUNQUOTA_SESSION"] = "nixs-s"
      let build = startProcess(tool("nix-build"), workingDir = root,
        env = env,
        args = ["--store", fixture.storeUri, root / "mixed.nix",
          "--argstr", "tag", "s", "--argstr", "count", $Derivations,
          "--argstr", "remoteCount", "6",
          "--argstr", "ledger", root / "ledger",
          "--argstr", "flock", tool("flock"),
          "--argstr", "script", root / "worker.sh",
          "--argstr", "toolPath", toolDir(),
          "--argstr", "seconds", "2", "--no-out-link", "--keep-going",
          "-v"],
        options = {poStdErrToStdOut})
      fixture.clients.add(build)
      # Every lease row of each local derivation, sampled every 100 ms.
      var rows: Table[string, seq[int]]
      var firstSeen, grantedAt: Table[string, float]
      while build.running:
        let (code, text) = cli(fixture.rqEnv, ["leases", "--json"])
        if code == 0:
          for lease in parseJson(text)["leases"]:
            let label = lease["label"].getStr()
            if "-w-s-" notin label: continue
            let id = lease["id"].getInt()
            if id notin rows.mgetOrPut(label, @[]): rows[label].add(id)
            if label notin firstSeen: firstSeen[label] = epochTime()
            if lease["state"].getStr() != "queued" and
                label notin grantedAt:
              grantedAt[label] = epochTime()
        fixture.noteHolders()
        sleep(100)
      let (_, output) = build.finish(30)
      var accepts = 0
      if fileExists(root / "remote.log"):
        for line in lines(root / "remote.log"):
          if line.startsWith("holding "): inc accepts
      echo "remote accepts: ", accepts
      check accepts >= 3
      let ledger = readLedger(root)
      check ledger.starts == Derivations * Cores
      if ledger.starts != Derivations * Cores: echo output
      check rows.len == Derivations
      for label, ids in rows:
        echo label, ": lease rows ", ids, " waited ",
          formatFloat(grantedAt.getOrDefault(label, epochTime()) -
            firstSeen[label], ffDecimal, 1), " s"
        check ids.len == 1
      check noHoldersLeft(fixture.holders)


when not (defined(linux) or defined(macosx)):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_nix_daemon_builds_within_budget", "Linux and macOS",
    "there is no nix-daemon on Windows, and the hook is built only on POSIX")
