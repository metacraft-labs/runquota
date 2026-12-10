## A PARTICIPANT'S WIDENED READ RETURNS AGGREGATES ONLY.
##
## One host-wide `runquotad` holds every user's sessions, leases and recorded
## executions. A participant -- a peer that is not a host administrator (root
## or the daemon's own uid on POSIX, `runquota_daemon/host_administrator`) --
## may still widen a read to the whole host, but since runquota `0dd4e95` it
## gets back only aggregates of another owner's work:
##
##   * `stats export --all-users`: the caller's own rows only, and
##     `scope_applied` says `owner-uid`; `stats top --all-users` (a ranking)
##     still widens to the host;
##   * `observations export --format sizing --all-users`: the caller's own
##     runs only; `profile` and `sizing` (aggregates) still widen;
##   * `sessions`, `leases`, `explain`, `status --json`, `pressure --json`:
##     another owner's sessions, session groups and leases appear only as
##     `{"other_owner":true, ...capacity fields}`, without names, labels,
##     stats keys, session ids or pids.
##
## THE FIXTURE: FOUR REAL UIDS, NONE SIMULATED. The approach is
## `t_shared_endpoint_second_uid`'s, and its helpers are repeated here from
## that file: concurrent `nix-build`s run as different `nixbld` users that
## share one build group, which is the only way this host offers to get
## several real kernel credential sets without root.
##
##   * D, `runquotad`, runs inside one long-running build. Its uid is the
##     daemon's own, so a client running as D IS A HOST ADMINISTRATOR: the
##     admin control below runs its queries from inside that same build;
##   * A runs inside a second, concurrent build: one finished lease under
##     project `rqpr-proj` (an execution row, captured because the daemon runs
##     with `--measurement capture=on`), then a `runquota run` lease it HOLDS
##     open in its own named session group, with build-wait pressure reports
##     on, until the test releases it;
##   * B runs inside a third build while A's lease is held: its own finished
##     lease in the same project, then, from inside its own held `runquota
##     run` lease, every widened query this file asserts on;
##   * the test process is a fourth uid and only orchestrates.
##
## WHAT IS ASSERTED, AND THE MUTATION THAT FAILS EACH (`runquota_daemon.nim`
## unless named otherwise):
##
## U.  Four distinct uids; A and B are not root; the admin control's uid IS
##     the daemon's (owner of the rendezvous). Not a mutation guard: without
##     it the file could be one uid "in a costume" and prove nothing.
## A1. A sees its OWN held session and lease in full (group name, stats key,
##     session id). Mutation: make `host_administrator.sees` compare against
##     the wrong owner (or answer false for every non-administrator) -- A's
##     own rows come back `other_owner` and this fails.
## S1. B's `stats export --all-users --json` says `scope_applied` `owner-uid`
##     and `owner_uid` B. Mutation: drop the `peerIsHostAdministrator` check
##     in `statsAnswer` (scope stays `request.scope`) -- it says `host`.
## S2. Every row in it is B's and none is A's key, and the raw text never
##     names A's key. Same mutation as S1: A's row comes back to B.
## S3. B's own finished row IS in it, with its figures (`duration_millis`,
##     `peak_rss_bytes`). Control: a downgrade that answered nobody would
##     pass S1/S2; this fails it.
## S4. B's `stats export rqpr/a-done --all-users --json` returns no row.
##     Mutation: as S1.
## S5. B's `stats top --all-users --json` is scoped `host` and ranks A's key
##     with `sample_count >= 1`: the ranking still counts A's work. Mutation:
##     drop `request.subject != statsSubjectRanking` from the downgrade --
##     the ranking narrows to B and loses A's key.
## Z1. B's sizing export header says `query.scope` `owner` and no execution
##     line carries A's key. Mutation: in `sizingAnswer` pass `msg.allUsers`
##     straight through (drop the `swExport`/administrator clause) -- the
##     header says `host` and A's execution is exported to B.
## Z2. B's own execution IS in that export. Control, as S3.
## Z3. B's `profile --all-users` is scoped `host` and counts more executions
##     than B's own `profile`; B's `sizing --all-users` sees more candidate
##     runs than B's own. Mutation: drop `msg.what != swExport or` so every
##     sizing answer narrows -- widened equals own and this fails.
## I1. B's `sessions --json` shows at least one `{"other_owner":true}` with
##     no other member, never A's group, while B's own session is shown in
##     full. Mutation: drop the `viewer.sees` check in `sessionsJson`.
## I2. B's `leases --json` shows another owner's lease by capacity only (id,
##     state, resources; no label, stats key, session id, child pid), never
##     A's held stats key, while B's own lease carries its stats key and
##     session id. Mutation: drop the `viewer.sees` check in `leasesJson`.
## I3. B's `explain <A's session>` returns A's lease(s), each `other_owner`
##     and without a session id or A's stats key. Mutation: as I2 (explain
##     is `leasesJson` filtered by session).
## I4. B's `status --json` `session_groups` holds another owner's group
##     without `name` and `owner_uid`, never A's group name, and B's own group
##     with its name and owner. Mutation: drop the `visible` branch in
##     `sessionGroupsJson`.
## I5. B's `pressure --json` (and the `pressure` member of `status --json`)
##     shows another owner's group and session by figures only, never A's
##     group name, and B's own group and session by name. Mutations: drop
##     either `viewer.sees` check in `pressureJson`.
## I8. B's `estimates` (through `tests/support/participant_client`: the
##     subject has no CLI verb) carries every learned row's figures but
##     withholds the scope of a row B did not teach: the row A's declarer
##     session taught (`rqpr/a-taught`, in session `ASession`) comes back
##     `scope_withheld`, and A's session name never appears, in a learned row
##     or a CPU estimate's key. Mutation: drop the `visible` test in
##     `estimatesJson` -- the scope comes back named. (B taught rows under
##     `session:runquota acquire` itself, so that name is B's to see.)
## I9. B's `topology --json` lists A's declared pool (declared through
##     `participant_client declare-pool`, held open by A) as
##     `{"other_owner":true, units, source}`, never by its name or owner.
##     Mutation: drop the `viewer.sees` check on declared pools in
##     `topologyJson`.
## I10. B's `config show` renders that pool by its units. Mutation: reading
##     `name` of an `other_owner` pool (`runquota_cli_support/config` without
##     the `other_owner` branch) raises a KeyError the verb reports as "could
##     not ask runquotad", so the pool line is missing.
## I11. A's declarer also HOLDS A LEASE demanding its pool: B's `leases
##     --json` shows that lease by capacity, its pool as
##     `{"other_owner_pool":true}`, and never the pool's name. Mutation:
##     render another owner's lease resources with `inspectionResourceJson`
##     (not `otherOwnerResourceJson`) and the name comes back.
## C1. The administrator control: the daemon's own uid runs
##     `stats export --all-users --json` and gets scope `host` with A's row
##     owned by A's uid. Mutation: drop the daemon-own-uid clause of
##     `peerIsHostAdministrator` -- the admin is narrowed like B. It also
##     proves A's row really was recorded, so S2 is not vacuous.
## C2. The admin's sizing export is scoped `host` and carries A's execution.
##     Mutation: as C1.
## C4. The admin's `estimates` names A's session scope and its
##     `topology --json` lists A's pool by name with A's owner id, and its
##     `leases --json` names the pool on A's pool lease: the rows I8, I9 and
##     I11 withhold exist. Mutation: drop `viewer.administrator or` from
##     `sees` (topology) or from `estimatesJson` (estimates).
## C3. The admin's `leases --json`, `explain` and `sessions --json` show A's
##     held lease with its stats key and session id, and A's group; its
##     `pressure --json` names A's group. Mutation: drop
##     `viewer.administrator or` from `sees`.
##
## NOT COVERED HERE: the `executions` and `extension rows` stats subjects
## have no CLI verb (`runquota stats` offers capture, top and export), and
## this file asserts only through the shipped CLI. They share `statsAnswer`'s
## downgrade with `export`, which S1-S4 guard.
##
## NO MOCKS: a real `runquotad` with capture on, the shipped `runquota` CLI,
## real distinct uids, real sessions, leases and pressure reports, and the
## daemon's own answers read back from files the querying uid wrote. The
## daemon's CPU pressure input is pinned to a zero-pressure file (in the 0755
## scratch root, readable by the daemon's build user) through its supported
## `--cpu-pressure-file` override, so admission does not depend on the
## shared host's load.

## POSIX ONLY, BY DESIGN. Administrators are recognised by uid here, and
## the distinct uids are Nix build users. Windows recognises them by SID and
## token (`host_administrator`) and has no build users to borrow; every case
## is reported skipped there.

when not defined(posix):
  # Each case still reports, skipped with the reason the runner requires of
  # every skip (scripts/test_case_verdict.sh), so the cases this file guards
  # on POSIX stay visible by name in the Windows run.
  import ../support/reasoned_skip

  const WindowsReason = "POSIX only by design: administrators are " &
    "recognised by uid and the second principal is a Nix build user; " &
    "Windows recognises administrators by SID and token " &
    "(host_administrator) and has no build users to borrow"

  suite "participant_reads_aggregates_only_preflight":
    for name in [
        "the probe and the shipped binaries are placed where a build user can reach them",
        "a real second uid is available"]:
      test name:
        skipBecause(WindowsReason)

  suite "participant_reads_aggregates_only":
    test "a participant's widened reads return aggregates only; an administrator sees rows":
      skipBecause(WindowsReason)
else:
  import std/[json, os, osproc, posix, sequtils, streams, strutils, tables,
    times, unittest]

  import daemon_binary
  import pinned_cpu_pressure
  import private_broker_owner
  import unwinding_require
  # The engine exports RUNQUOTA_ENDPOINT_SCOPE=private to every action it runs;
  # this file asserts host-scope policy, so it must not inherit that.
  useHostEndpointScope()

  const probeSource = "tests/support/rendezvous_probe.nim"

  const
    Project = "rqpr-proj"
    EntryPoint = "rqpr-entry"
    ADoneKey = "rqpr/a-done"
      ## A's finished lease: its execution row is what B must not read.
    BDoneKey = "rqpr/b-done"
    AHeldKey = "rqpr/a-held"
      ## A's held lease: its stats key is an identifying detail.
    BHeldKey = "rqpr/b-held"
    AGroup = "rqpr-a-group-identifying"
      ## A's session group name: an identifying detail. Distinct from every
      ## stats key so a substring check on one cannot match the other.
    BGroup = "rqpr-b-group"
    APool = "rqpr-a-pool-identifying"
      ## A's declared pool: its name is an identifying detail.
    ASession = "rqpr-a-session-identifying"
      ## The name of the session A's declarer opens and teaches a row in:
      ## an identifying detail.
    ATaughtKey = "rqpr/a-taught"

  var clientBinary = ""
    ## `tests/support/participant_client`, built in the preflight.

  proc ownerOf(path: string): int64 =
    var info: Stat
    if lstat(path.cstring, info) != 0: return -1
    int64(info.st_uid)

  # ---------------------------------------------------------------------------
  # Build-user plumbing, as in `t_shared_endpoint_second_uid` (see the
  # comments there for why each detail is load-bearing).
  # ---------------------------------------------------------------------------

  const requiredFixtureTools = ["bash", "mkdir", "chmod", "cp", "rm",
                                "sleep", "printf", "id", "grep", "sqlite3"]
    ## `sqlite3` is on the daemon build's PATH because the observation store
    ## shells out to it; `grep` is B's wait for the rows to land.

  proc requireFixtureTool(name: string): string =
    # Preserve named argv[0] dispatch for Nix coreutils multicall aliases.
    result = findExe(name, followSymlinks = false)
    if result.len == 0 or not result.startsWith("/nix/store/"):
      raise newException(ValueError,
        "participant-read fixture requires an immutable Nix-backed tool: " &
        name)

  let fixtureTools = block:
    var selected = initTable[string, string]()
    for name in requiredFixtureTools:
      selected[name] = requireFixtureTool(name)
    selected

  proc fixtureToolRoots(): seq[string] =
    for name in requiredFixtureTools:
      let path = fixtureTools[name]
      let boundary = path.find('/', "/nix/store/".len)
      if boundary < 0:
        raise newException(ValueError,
          "invalid immutable fixture tool path: " & name)
      let root = path[0 ..< boundary]
      if root notin result: result.add(root)

  proc fixturePath(): string =
    var directories: seq[string] = @[]
    for name in requiredFixtureTools:
      let directory = parentDir(fixtureTools[name])
      if directory notin directories: directories.add(directory)
    directories.join(":")

  proc nixBuildExe(): string =
    # `followSymlinks = false` IS LOAD-BEARING: `nix-build` is the multicall
    # `nix` binary dispatching on argv[0].
    findExe("nix-build", followSymlinks = false)

  proc buildArgs(expression: string): seq[string] =
    # A sandboxed build has a private /tmp and could not reach the socket;
    # build-user separation and kernel permission checks stay intact.
    @["--no-out-link", "--option", "sandbox", "false", expression]

  proc script(lines: varargs[string]): string =
    ## Joined with EXPLICIT newlines (see `t_shared_endpoint_second_uid`:
    ## triple-quoted seams silently merge lines).
    lines.join("\n") & "\n"

  proc writeExpression(workDir, nonce, scriptPath: string): string =
    result = workDir / "probe.nix"
    writeFile(result,
      "derivation {\n" &
      "  name = \"rq-rqpr-" & nonce & "\";\n" &
      "  system = builtins.currentSystem;\n" &
      "  builder = builtins.storePath \"" & fixtureTools["bash"] & "\";\n" &
      "  runtimeToolRoots = [ " & fixtureToolRoots().mapIt(
        "(builtins.storePath \"" & it & "\")").join(" ") & " ];\n" &
      "  args = [ \"" & scriptPath & "\" ];\n" &
      "}\n")

  proc prepareBuild(label, body: string): tuple[workDir, expression: string] =
    ## The derivation name carries a nonce: two invocations are two builds,
    ## never one build and a cache hit.
    let nonce = $getCurrentProcessId() & "-" & $int(epochTime() * 1000.0) &
      "-" & label
    let workDir = "/tmp" / ("rqnix" & nonce)
    createDir(workDir)
    discard chmod(workDir.cstring, Mode(0o755))
    let scriptPath = workDir / "build.sh"
    writeFile(scriptPath, body)
    discard chmod(scriptPath.cstring, Mode(0o755))
    (workDir, writeExpression(workDir, nonce, scriptPath))

  proc runAsSecondUid(label, body: string): string =
    ## Runs `body` as a Nix build user and returns what it wrote to `$out`.
    let (workDir, expression) = prepareBuild(label, body)
    let built = execProcess(nixBuildExe(),
      args = buildArgs(expression),
      env = nil, options = {poStdErrToStdOut})
    var storePath = ""
    for line in built.splitLines():
      let trimmed = line.strip()
      if trimmed.startsWith("/nix/store/"):
        storePath = trimmed
    if storePath.len == 0 or not fileExists(storePath):
      echo "  nix-build produced no output for " & label & ":"
      echo built
      return ""
    result = readFile(storePath)
    removeDir(workDir)

  var backgroundWorkDirs: seq[string] = @[]

  proc startAsSecondUid(label, body: string): Process =
    ## The same, left RUNNING, so a concurrent build holds another uid.
    let (workDir, expression) = prepareBuild(label, body)
    backgroundWorkDirs.add(workDir)
    startProcess(nixBuildExe(), args = buildArgs(expression),
      options = {poStdErrToStdOut})

  proc cleanBackgroundWorkDirs() =
    for workDir in backgroundWorkDirs:
      try:
        removeDir(workDir)
      except OSError:
        discard
    backgroundWorkDirs.setLen(0)

  proc stopBuild(build: Process; timeoutMillis: int) =
    discard build.waitForExit(timeoutMillis)
    if build.running:
      build.terminate()
      discard build.waitForExit(10_000)
    if build.running:
      build.kill()
      discard build.waitForExit(10_000)

  proc parseReport(text: string): Table[string, string] =
    result = initTable[string, string]()
    for line in text.splitLines():
      let at = line.find('=')
      if at > 0:
        result[line[0 ..< at]] = line[at + 1 .. ^1]

  proc gidsIn(field: string): seq[int64] =
    for part in field.split(','):
      if part.len > 0:
        try:
          result.add(int64(parseBiggestInt(part.strip())))
        except ValueError:
          discard

  # ---------------------------------------------------------------------------
  # The queries. ONE LIST, run by B (a participant) and by the daemon's own
  # uid (the administrator), so the two answers differ only by who asked.
  # ---------------------------------------------------------------------------

  const ASessionMarker = "@A_SESSION_FILE@"

  const Queries = [
    ("sessions.json", "sessions --json"),
    ("leases.json", "leases --json"),
    ("explain-a.json", "explain \"$(< " & ASessionMarker & ")\""),
    ("status.json", "status --json"),
    ("pressure.json", "pressure --json"),
    # The HUMAN renderer too: it read every group's `owner_uid` and crashed
    # on another owner's group, which carries none.
    ("pressure.txt", "pressure"),
    ("stats-export.json", "stats export --all-users --json"),
    ("stats-export-a.json", "stats export " & ADoneKey & " --all-users --json"),
    ("stats-top.json", "stats top --all-users --json"),
    ("sizing-export.ndjson", "observations export --format sizing --project " &
      Project & " --all-users --redact none"),
    ("profile-wide.json", "profile --project " & Project & " --all-users --json"),
    ("profile-own.json", "profile --project " & Project & " --json"),
    ("sizing-wide.json", "sizing --project " & Project &
      " --cpus 1 --all-users --json"),
    ("sizing-own.json", "sizing --project " & Project & " --cpus 1 --json"),
    ("topology.json", "topology --json"),
    ("config.txt", "config show")]

  proc queryLines(cli, outDir, aSessionFile: string): seq[string] =
    ## Shell lines running every query into `outDir/<file>`, stderr beside
    ## it. `|| true`: an exit status of 3 (no rows in scope) is an answer.
    for (file, args) in Queries:
      result.add(cli & " " & args.replace(ASessionMarker, aSessionFile) &
        " > " & quoteShell(outDir / file) &
        " 2> " & quoteShell(outDir / (file & ".err")) & " || true")
    # `estimates` has no CLI verb: the library client asks for it.
    result.add(clientBinary & " inspect estimates > " &
      quoteShell(outDir / "estimates.json") & " 2> " &
      quoteShell(outDir / "estimates.json.err") & " || true")
    # `ExportSince` has no CLI verb yet (the shipper is a separate program).
    result.add(clientBinary & " export > " &
      quoteShell(outDir / "export.txt") & " 2> " &
      quoteShell(outDir / "export.txt.err") & " || true")

  proc clientExports(socketPath: string; memberGid, daemonUid: int64):
      seq[string] =
    ## A client build's environment. `RUNQUOTA_STRICT`: a launcher that
    ## cannot reach the daemon must REFUSE, not run its command unleased --
    ## an unleased held lease would leave nothing for B to be shown.
    @["export PATH=" & quoteShell(fixturePath()),
      "export RUNQUOTA_ENDPOINT_GROUP=" & $memberGid,
      "export RUNQUOTA_ENDPOINT_OWNER_UID=" & $daemonUid,
      "export RUNQUOTA_SOCKET=" & quoteShell(socketPath),
      "export RUNQUOTA_STRICT=1"]

  proc heldLeaseCommand(cli, group, statsKey, heldScript: string): string =
    ## A lease held for as long as `heldScript` runs, in session group
    ## `group`, reporting build-wait pressure (so its session and group
    ## appear in the pressure answer at all: only reporting ones do).
    "RUNQUOTA_SESSION=" & quoteShell(group) &
      " RUNQUOTA_MEASUREMENT=pressure-reports=on " & cli &
      " run --width 1 --adapter none --stats-key " & statsKey & " -- " &
      quoteShell(fixtureTools["bash"]) & " " & quoteShell(heldScript)

  proc finishedLeaseCommand(cli, label, statsKey: string): string =
    cli & " acquire --cpu 1000 --mem 64MB --label " & label &
      " --stats-key " & statsKey & " --project " & Project &
      " --entry-point " & EntryPoint & " -- " &
      quoteShell(fixtureTools["printf"]) & " " & quoteShell("%s\\n") & " " &
      label & "-ok"

  # ---------------------------------------------------------------------------
  # Reading answers back.
  # ---------------------------------------------------------------------------

  proc readJson(path: string): JsonNode =
    if not fileExists(path):
      echo "  missing answer: " & path
      return newJNull()
    let text = readFile(path)
    try:
      result = parseJson(text)
    except CatchableError:
      echo "  not JSON: " & path & ":\n" & text
      if fileExists(path & ".err"): echo readFile(path & ".err")
      result = newJNull()

  proc readNdjson(path: string): seq[JsonNode] =
    if not fileExists(path):
      echo "  missing answer: " & path
      return
    for line in readFile(path).splitLines():
      if line.strip().len == 0: continue
      try:
        result.add(parseJson(line))
      except CatchableError:
        echo "  not a JSON line in " & path & ": " & line

  proc rawText(path: string): string =
    if fileExists(path): readFile(path) else: ""

  # Every reader below tolerates a nil or non-object node (`{}` on a missing
  # key yields nil): a malformed answer fails the `check` that reads it
  # rather than crashing the suite before its cleanup.
  proc elemsOf(node: JsonNode; key: string): seq[JsonNode] =
    if not node.isNil and node.kind == JObject and node.hasKey(key) and
        node[key].kind == JArray:
      result = node[key].getElems()

  proc strOf(node: JsonNode; key: string): string =
    if not node.isNil and node.kind == JObject and node.hasKey(key) and
        node[key].kind == JString:
      node[key].getStr()
    else: ""

  proc intOf(node: JsonNode; key: string): int64 =
    if not node.isNil and node.kind == JObject and node.hasKey(key) and
        node[key].kind == JInt:
      int64(node[key].getBiggestInt())
    else: -1'i64

  proc isOtherOwner(node: JsonNode): bool =
    not node.isNil and node.kind == JObject and node.hasKey("other_owner") and
      node["other_owner"].kind == JBool and node["other_owner"].getBool()

  proc profiledExecutions(answer: JsonNode): int64 =
    ## Every execution a `profile` answer counted, complete or not.
    for entry in elemsOf(answer, "profiles"):
      result += max(0'i64, intOf(entry, "executions")) +
        max(0'i64, intOf(entry, "executions_incomplete"))

  proc candidateRuns(answer: JsonNode): int64 =
    if not answer.isNil and answer.kind == JObject and
        answer.hasKey("runs"):
      intOf(answer["runs"], "candidates")
    else: -1'i64

  proc uidIn(path: string): int64 =
    if not fileExists(path): return -1
    try: int64(parseBiggestInt(readFile(path).strip()))
    except ValueError: -1'i64

  proc sizingHeader(lines: seq[JsonNode]): JsonNode =
    for line in lines:
      if strOf(line, "type") == "header": return line
    newJNull()

  proc exportedExecutionKeys(lines: seq[JsonNode]): seq[string] =
    for line in lines:
      if strOf(line, "type") == "execution":
        result.add(strOf(line, "command_stats_id"))

  proc waitForFile(path: string; seconds: int; build: Process = nil): bool =
    for _ in 0 ..< seconds * 10:
      if fileExists(path): return true
      if not build.isNil and not build.running: return fileExists(path)
      sleep(100)
    fileExists(path)

  # ---------------------------------------------------------------------------
  # Preflight: binaries a build user can execute, and a real second uid.
  # ---------------------------------------------------------------------------

  var builderUid = -1'i64
  var memberGid = -1'i64
  var probeBinary = ""
  var toolDir = ""

  suite "participant_reads_aggregates_only_preflight":
    test "the probe and the shipped binaries are placed where a build user can reach them":
      ## Under shared /tmp: a home directory can be untraversable to a build
      ## user (see `t_shared_endpoint_second_uid`).
      check fileExists(probeSource)
      check fileExists(daemonPath())
      check fileExists(cliPath())
      toolDir = "/tmp" / ("rqprbin" & $getCurrentProcessId())
      removeDir(toolDir)
      createDir(toolDir)
      check chmod(toolDir.cstring, Mode(0o755)) == 0
      let compiler = findExe("nim")
      check compiler.len > 0
      if compiler.len > 0:
        let binaryPath = toolDir / "probe"
        # The inner compile inherits this file's build mode, as the model
        # file's does.
        var probeArgs = @["c", "--threads:on",
          "--nimcache:build/nimcache/rendezvous_probe_participant_reads",
          "--out:" & binaryPath]
        when defined(release):
          probeArgs.add("-d:release")
        probeArgs.add(probeSource)
        let build = execProcess(compiler, args = probeArgs,
          env = nil, options = {poStdErrToStdOut})
        if not fileExists(binaryPath):
          echo build
        check fileExists(binaryPath)
        if fileExists(binaryPath):
          check chmod(binaryPath.cstring, Mode(0o755)) == 0
          probeBinary = binaryPath
        let clientPath = toolDir / "participant_client"
        var clientArgs = @["c", "--threads:on",
          "--nimcache:build/nimcache/participant_client_participant_reads",
          "--out:" & clientPath]
        when defined(release):
          clientArgs.add("-d:release")
        clientArgs.add("tests/support/participant_client.nim")
        let clientBuild = execProcess(compiler, args = clientArgs,
          env = nil, options = {poStdErrToStdOut})
        if not fileExists(clientPath):
          echo clientBuild
        check fileExists(clientPath)
        if fileExists(clientPath):
          check chmod(clientPath.cstring, Mode(0o755)) == 0
          clientBinary = clientPath
        copyFile(daemonPath(), toolDir / "runquotad")
        copyFile(cliPath(), toolDir / "runquota")
        check chmod((toolDir / "runquotad").cstring, Mode(0o755)) == 0
        check chmod((toolDir / "runquota").cstring, Mode(0o755)) == 0

    test "a real second uid is available":
      check nixBuildExe().len > 0
      check probeBinary.len > 0
      if nixBuildExe().len > 0 and probeBinary.len > 0:
        # The group list is read with `getgroups` through the probe, not with
        # `id -G`: inside a build only the kernel's answer is true.
        let report = parseReport(runAsSecondUid("ids", script(
          "set -e",
          "export PATH=" & quoteShell(fixturePath()),
          probeBinary & " /tmp/rq-no-such-socket > \"$out\" 2>&1")))
        check report.hasKey("uid")
        if report.hasKey("uid"):
          builderUid = int64(parseBiggestInt(report["uid"]))
          let groups = gidsIn(report.getOrDefault("groups"))
          check builderUid != int64(getuid())
          require groups.len > 0
          # The build group every build user shares: the daemon's socket is
          # reached through it, by A, by B and by the daemon's own client.
          memberGid = groups[0]
          echo "  build user " & $builderUid & " groups " & $groups

  # ---------------------------------------------------------------------------
  # The clause.
  # ---------------------------------------------------------------------------

  suite "participant_reads_aggregates_only":
    test "a participant's widened reads return aggregates only; an administrator sees rows":
      if builderUid < 0 or memberGid < 0 or toolDir.len == 0:
        echo "  NOT RUN: the preflight above did not produce a build user"
        check false
      else:
        let cli = toolDir / "runquota"
        let root = "/tmp" / ("rqpr" & $getCurrentProcessId())
        removeDir(root)
        createDir(root)
        check chmod(root.cstring, Mode(0o755)) == 0
        let rv = root / "rv"
        createDir(rv)
        # 1777: each build user makes its own directory here. Each makes it
        # 0777 and its files 0644, so this process can read and remove them.
        check chmod(rv.cstring, Mode(0o1777)) == 0
        let socketPath = rv / "ep" / "d.sock"
        let dbPath = rv / "state" / "obs.sqlite"
        let stopFlag = rv / "stop"
        let releaseFlag = rv / "release"
        let adminRequest = rv / "admin-request"
        let aSessionFile = rv / "a-session"
        let aDir = rv / "a"
        let bDir = rv / "b"
        let adminDir = rv / "admin"
        let sleepTool = quoteShell(fixtureTools["sleep"])
        # `--cpu-pressure-file <path>`, written where the daemon's build user
        # can read it. Made world-readable explicitly: the write follows this
        # process's umask, and under 077 that uid would read the signal as
        # unavailable rather than as zero pressure.
        let pressureArgs = pinnedCpuPressureArgs(root)
        setFilePermissions(pressureArgs[1],
          {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead})

        # D: the daemon, and the ADMINISTRATOR'S queries, run as the same
        # build user, so the admin control is the daemon's own uid.
        var daemonLines = @[
          "set -e",
          "export PATH=" & quoteShell(fixturePath()),
          "export RUNQUOTA_ENDPOINT_GROUP=" & $memberGid,
          "broker_uid=$(" & quoteShell(fixtureTools["id"]) & " -u)",
          "case \"$broker_uid\" in ''|*[!0-9]*) exit 1;; esac",
          "export RUNQUOTA_ENDPOINT_OWNER_UID=\"$broker_uid\"",
          "mkdir -p " & rv & "/state",
          "chmod 0755 " & rv & "/state",
          toolDir & "/runquotad --socket " & socketPath &
            " --observation-db " & dbPath &
            # Capture is off by default; the rows under test are captured.
            " --measurement capture=on" &
            " --host-identity-file " & rv & "/state/host-id" &
            " " & quoteShell(pressureArgs[0]) & " " &
            quoteShell(pressureArgs[1]) &
            " > " & rv & "/daemon.log 2>&1 &",
          "pid=$!",
          "export RUNQUOTA_SOCKET=" & quoteShell(socketPath),
          "export RUNQUOTA_STRICT=1",
          "j=0",
          "while [ $j -lt 600 ]; do",
          "  [ -S " & socketPath & " ] && break",
          "  " & sleepTool & " 0.1",
          "  j=$((j+1))",
          "done",
          "echo ready > " & rv & "/ready",
          "i=0",
          "while [ $i -lt 4500 ]; do",
          "  if [ -e " & adminRequest & " ] && [ ! -e " & adminDir &
            "/done ]; then",
          "    mkdir -p " & adminDir,
          "    chmod 0777 " & adminDir,
          "    id -u > " & adminDir & "/uid"]
        for line in queryLines(cli, adminDir, aSessionFile):
          daemonLines.add("    " & line)
        daemonLines.add(@[
          "    chmod 0644 " & adminDir & "/* || true",
          "    echo done > " & adminDir & "/done",
          "    chmod 0644 " & adminDir & "/done || true",
          "  fi",
          "  [ -e " & stopFlag & " ] && break",
          "  kill -0 $pid 2>/dev/null || break",
          "  " & sleepTool & " 0.2",
          "  i=$((i+1))",
          "done",
          "kill $pid 2>/dev/null || true",
          sleepTool & " 0.5",
          "kill -9 $pid 2>/dev/null || true",
          "cp " & rv & "/daemon.log \"$out\" 2>/dev/null || " &
            "echo no-daemon-log > \"$out\"",
          # Only the build user can remove what it made under 0750/0755.
          "rm -rf " & rv & "/ep " & rv & "/state"])
        var daemon = startAsSecondUid("daemon", script(daemonLines))
        var aBuild: Process = nil
        let readyFlag = rv / "ready"
        let daemonLog = rv / "daemon.log"
        try:
          # CAPTURE READINESS, not socket readiness: sessions opened while
          # the store is still being verified are not recorded.
          var captureReady = false
          for _ in 0 ..< 1200:
            if fileExists(readyFlag) and fileExists(daemonLog):
              for line in readFile(daemonLog).splitLines():
                if line.startsWith("runquota observation store ") and
                    line.endsWith("; capture enabled"):
                  captureReady = true
                  break
              if captureReady: break
            sleep(50)
          if not captureReady and fileExists(daemonLog):
            echo readFile(daemonLog)
          requireUnwinding(captureReady,
            "the daemon build never reported capture enabled")
          let daemonUid = ownerOf(rv / "ep")
          requireUnwinding(daemonUid >= 0, "no rendezvous directory")

          # -------------------------------------------------------------
          # A: one finished lease, then one HELD in its own named group.
          # -------------------------------------------------------------
          let aHeldScript = root / "a-held.sh"
          writeFile(aHeldScript, script(
            "id -u > " & aDir & "/uid",
            # A's own view, read while its lease is held: the A1 control,
            # and where this test learns A's session id for `explain`.
            cli & " sessions --json > " & aDir & "/sessions.json 2> " &
              aDir & "/sessions.err || true",
            cli & " leases --json > " & aDir & "/leases.json 2> " &
              aDir & "/leases.err || true",
            # A's DECLARED POOL, held by its own session until the release:
            # a declaration is in force only while a session that made it
            # is open.
            clientBinary & " declare-pool " & APool & " 3 " & aDir &
              "/pool-declared " & releaseFlag & " " & ASession & " 2> " &
              aDir & "/pool.err &",
            "j=0",
            "while [ ! -e " & aDir & "/pool-declared ] && [ $j -lt 300 ]; do",
            "  " & sleepTool & " 0.1",
            "  j=$((j+1))",
            "done",
            "chmod 0644 " & aDir & "/* || true",
            "echo held > " & aDir & "/held",
            "chmod 0644 " & aDir & "/held || true",
            "i=0",
            "while [ $i -lt 4500 ]; do",
            "  [ -e " & releaseFlag & " ] && break",
            "  " & sleepTool & " 0.2",
            "  i=$((i+1))",
            "done"))
          check chmod(aHeldScript.cstring, Mode(0o644)) == 0
          aBuild = startAsSecondUid("member-a", script(
            clientExports(socketPath, memberGid, daemonUid) & @[
            "mkdir -p " & aDir,
            "chmod 0777 " & aDir,
            "{",
            "  echo '--- finished lease ---'",
            "  " & finishedLeaseCommand(cli, "rqpr-a-done", ADoneKey),
            "  echo \"acquire_exit=$?\"",
            "  echo '--- held lease ---'",
            "  " & heldLeaseCommand(cli, AGroup, AHeldKey, aHeldScript),
            "  echo \"run_exit=$?\"",
            "} > " & aDir & "/build.log 2>&1",
            "chmod 0644 " & aDir & "/build.log || true",
            "cp " & aDir & "/build.log \"$out\""]))
          let aHeld = waitForFile(aDir / "held", 300, aBuild)
          if not aHeld:
            if fileExists(aDir / "build.log"): echo readFile(aDir / "build.log")
            if not aBuild.running: echo aBuild.outputStream.readAll()
          requireUnwinding(aHeld, "member A never held its lease")

          let aUid = uidIn(aDir / "uid")
          # A1: A sees its own held lease and session in full.
          var aSession = -1'i64
          for lease in elemsOf(readJson(aDir / "leases.json"), "leases"):
            if strOf(lease, "command_stats_id") == AHeldKey:
              check not lease.isOtherOwner
              aSession = intOf(lease, "session_id")
          check aSession > 0
          check elemsOf(readJson(aDir / "sessions.json"), "sessions").anyIt(
            strOf(it, "session_group") == AGroup and not it.isOtherOwner)
          requireUnwinding(aSession > 0, "A's own lease listing had no " &
            "session id for its held lease")
          writeFile(aSessionFile, $aSession & "\n")
          # B and the administrator read it; this process's umask must not
          # decide whether they can.
          check chmod(aSessionFile.cstring, Mode(0o644)) == 0

          # -------------------------------------------------------------
          # B: its own finished lease, then every widened query, asked from
          # inside its own held lease while A's is held too.
          # -------------------------------------------------------------
          let bHeldScript = root / "b-held.sh"
          var bHeldLines = @[
            "id -u > " & bDir & "/uid",
            # Pressure reports are one-way frames on the run's own
            # connection; give the daemon time to fold B's in.
            sleepTool & " 1"]
          bHeldLines.add(queryLines(cli, bDir, aSessionFile))
          bHeldLines.add(@[
            "chmod 0644 " & bDir & "/* || true",
            "echo done > " & bDir & "/done",
            "chmod 0644 " & bDir & "/done || true"])
          writeFile(bHeldScript, script(bHeldLines))
          check chmod(bHeldScript.cstring, Mode(0o644)) == 0
          let bText = runAsSecondUid("member-b", script(
            clientExports(socketPath, memberGid, daemonUid) & @[
            "mkdir -p " & bDir,
            "chmod 0777 " & bDir,
            "{",
            "  echo '--- finished lease ---'",
            "  " & finishedLeaseCommand(cli, "rqpr-b-done", BDoneKey),
            "  echo \"acquire_exit=$?\"",
            # Both finished rows must have landed before the queries run, or
            # an empty answer could be timing, not scoping. The RANKING is
            # the one widened read that may name A's key, so it is the wait.
            "  j=0",
            "  while [ $j -lt 300 ]; do",
            "    " & cli & " stats top --all-users --json > " & bDir &
              "/top-wait.json 2>/dev/null || true",
            "    if grep -q -F " & ADoneKey & " " & bDir & "/top-wait.json && " &
              "grep -q -F " & BDoneKey & " " & bDir & "/top-wait.json; then",
            "      break",
            "    fi",
            "    " & sleepTool & " 0.2",
            "    j=$((j+1))",
            "  done",
            "  echo \"rows_waited=$j\"",
            "  echo '--- held lease ---'",
            "  " & heldLeaseCommand(cli, BGroup, BHeldKey, bHeldScript),
            "  echo \"run_exit=$?\"",
            "} > " & bDir & "/build.log 2>&1",
            "chmod 0644 " & bDir & "/build.log || true",
            "cp " & bDir & "/build.log \"$out\""]))
          if not fileExists(bDir / "done"):
            echo bText
          requireUnwinding(fileExists(bDir / "done"),
            "member B did not finish its queries")
          let bUid = uidIn(bDir / "uid")

          # U: four distinct real uids, and neither member is root.
          let me = int64(getuid())
          echo "  daemon " & $daemonUid & ", A " & $aUid & ", B " & $bUid &
            ", test " & $me
          check aUid > 0
          check bUid > 0
          check aUid != bUid
          check aUid != daemonUid
          check bUid != daemonUid
          check aUid != me
          check bUid != me
          check daemonUid != me

          # ----- S: stats rows ------------------------------------------
          let bExport = readJson(bDir / "stats-export.json")
          check strOf(bExport, "scope_applied") == "owner-uid"     # S1
          check intOf(bExport, "owner_uid") == bUid                # S1
          let bRows = elemsOf(bExport, "rows")
          for row in bRows:                                         # S2
            check intOf(row, "owner_uid") == bUid
            check strOf(row, "command_stats_id") != ADoneKey
          check ADoneKey notin rawText(bDir / "stats-export.json")  # S2
          var bOwnRow = false                                       # S3
          for row in bRows:
            if strOf(row, "command_stats_id") == BDoneKey and
                row.hasKey("duration_millis") and
                row.hasKey("peak_rss_bytes"):
              bOwnRow = true
          check bOwnRow

          let bExportA = readJson(bDir / "stats-export-a.json")     # S4
          check bExportA.kind == JObject
          check strOf(bExportA, "scope_applied") == "owner-uid"
          check elemsOf(bExportA, "rows").len == 0

          let bTop = readJson(bDir / "stats-top.json")              # S5
          check strOf(bTop, "scope_applied") == "host"
          var aRanked = false
          for profile in elemsOf(bTop, "profiles"):
            for entry in elemsOf(profile, "rankings"):
              if strOf(entry, "stats_key") == ADoneKey and
                  intOf(entry, "sample_count") >= 1:
                aRanked = true
          check aRanked

          # ----- Z: sizing ----------------------------------------------
          let bSizing = readNdjson(bDir / "sizing-export.ndjson")
          let bHeader = sizingHeader(bSizing)                       # Z1
          check bHeader.kind == JObject
          if bHeader.kind == JObject:
            check strOf(bHeader{"query"}, "scope") == "owner"
          let bSizingKeys = exportedExecutionKeys(bSizing)
          check ADoneKey notin bSizingKeys                          # Z1
          check BDoneKey in bSizingKeys                             # Z2

          # F1: A FLEET EXPORT IS A HOST ADMINISTRATOR'S ONLY. B is refused
          # as denied; the admin control (below) gets past the check and is
          # told this host does not ship. Mutation: dropping the check in
          # `handleFleetRequest` gives B the admin's answer.
          check "only a host administrator may export" in
            rawText(bDir / "export.txt.err")
          let profileWide = readJson(bDir / "profile-wide.json")    # Z3
          let profileOwn = readJson(bDir / "profile-own.json")
          check strOf(profileWide, "scope") == "host"
          check strOf(profileOwn, "scope") == "owner"
          check profiledExecutions(profileOwn) >= 1
          check profiledExecutions(profileWide) >
            profiledExecutions(profileOwn)
          let sizingWide = readJson(bDir / "sizing-wide.json")
          let sizingOwn = readJson(bDir / "sizing-own.json")
          check strOf(sizingWide, "scope") == "host"
          check candidateRuns(sizingOwn) >= 1
          check candidateRuns(sizingWide) > candidateRuns(sizingOwn)

          # ----- I: inspection ------------------------------------------
          let bSessions = elemsOf(readJson(bDir / "sessions.json"), "sessions")
          check bSessions.anyIt(it.isOtherOwner)                    # I1
          for session in bSessions:
            if session.isOtherOwner:
              check session.len == 1
            check strOf(session, "session_group") != AGroup
          check bSessions.anyIt(strOf(it, "session_group") == BGroup and
            intOf(it, "id") > 0 and it.hasKey("name"))
          check AGroup notin rawText(bDir / "sessions.json")

          let bLeases = elemsOf(readJson(bDir / "leases.json"), "leases")
          check bLeases.anyIt(it.isOtherOwner)                      # I2
          for lease in bLeases:
            if lease.isOtherOwner:
              check intOf(lease, "id") > 0
              check lease.hasKey("state")
              check lease.hasKey("resources")
              for hidden in ["label", "command_stats_id", "session_id",
                             "child_process_id", "candidate_id"]:
                check not lease.hasKey(hidden)
          check AHeldKey notin rawText(bDir / "leases.json")
          check bLeases.anyIt(strOf(it, "command_stats_id") == BHeldKey and
            intOf(it, "session_id") > 0)

          let bExplain = elemsOf(readJson(bDir / "explain-a.json"), "leases")
          check bExplain.len >= 1                                   # I3
          for lease in bExplain:
            check lease.isOtherOwner
            check not lease.hasKey("session_id")
          check AHeldKey notin rawText(bDir / "explain-a.json")

          let bStatus = readJson(bDir / "status.json")              # I4
          check bStatus.kind == JObject
          let bGroups = elemsOf(bStatus, "session_groups")
          check bGroups.anyIt(it.isOtherOwner)
          for group in bGroups:
            if group.isOtherOwner:
              check not group.hasKey("name")
              check not group.hasKey("owner_uid")
            check strOf(group, "name") != AGroup
          check bGroups.anyIt(strOf(it, "name") == BGroup and
            intOf(it, "owner_uid") == bUid)

          # I5: the pressure answer, standalone and inside `status --json`.
          let bPressure = readJson(bDir / "pressure.json")
          var pressureAnswers = @[bPressure]
          if bStatus.kind == JObject and bStatus.hasKey("pressure"):
            pressureAnswers.add(bStatus["pressure"])
          else:
            check false
          for answer in pressureAnswers:
            let groups = elemsOf(answer, "groups")
            check groups.anyIt(it.isOtherOwner)
            for group in groups:
              if group.isOtherOwner:
                check not group.hasKey("name")
                check not group.hasKey("owner_uid")
              check strOf(group, "name") != AGroup
            check groups.anyIt(strOf(it, "name") == BGroup and
              intOf(it, "owner_uid") == bUid)
            let sessions = elemsOf(answer, "sessions")
            check sessions.anyIt(it.isOtherOwner)
            for session in sessions:
              if session.isOtherOwner:
                check not session.hasKey("session_id")
                check not session.hasKey("name")
                check not session.hasKey("group")
              check strOf(session, "group") != AGroup
            check sessions.anyIt(strOf(it, "group") == BGroup and
              intOf(it, "session_id") > 0)
          check AGroup notin rawText(bDir / "pressure.json")
          # I6: NOTHING of A's identity anywhere in `status --json`: not in
          # `capacity.groups`, not in `virtual_machines`, not in
          # `session_groups` or `pressure` (each checked above). Mutation:
          # rendering `capacity.groups` without the viewer puts A's group
          # name here.
          check AGroup notin rawText(bDir / "status.json")
          # I7: the human `pressure` renders another owner's group by its
          # figures, and does not crash. Mutation: reading `owner_uid` of
          # an `other_owner` group without a nil check (the old renderer)
          # exits with a defect and an empty output.
          check "group of another owner" in rawText(bDir / "pressure.txt")
          check AGroup notin rawText(bDir / "pressure.txt")
          # I8: the learned rows' figures, without another session's name.
          let bEstimates = elemsOf(readJson(bDir / "estimates.json"),
            "estimates")
          check bEstimates.anyIt(strOf(it, "command_stats_id") == ATaughtKey and
            it{"scope_withheld"}.getBool and it{"scope"}.kind == JNull)
          check ASession notin rawText(bDir / "estimates.json")
          # I9: A's pool by its units only.
          check fileExists(aDir / "pool-declared")
          let bPools = elemsOf(readJson(bDir / "topology.json"), "pools")
          check bPools.anyIt(it.isOtherOwner and intOf(it, "units") == 3)
          for pool in bPools:
            if pool.isOtherOwner:
              check not pool.hasKey("name")
              check not pool.hasKey("owner")
          check APool notin rawText(bDir / "topology.json")
          # I10: the human renderer of the same answer.
          check "a pool another owner's open sessions declared = 3" in
            rawText(bDir / "config.txt")
          check APool notin rawText(bDir / "config.txt")
          # I11: A's pool lease, by capacity only.
          check elemsOf(readJson(bDir / "leases.json"), "leases").anyIt(
            it.isOtherOwner and elemsOf(it{"resources"}, "named_pools").anyIt(
              it{"other_owner_pool"}.getBool))
          check APool notin rawText(bDir / "leases.json")
          check APool notin rawText(bDir / "explain-a.json")

          # -------------------------------------------------------------
          # C: the ADMINISTRATOR, the daemon's own uid, while A still holds.
          # -------------------------------------------------------------
          writeFile(adminRequest, "admin\n")
          let adminDone = waitForFile(adminDir / "done", 120, daemon)
          if not adminDone and fileExists(daemonLog): echo readFile(daemonLog)
          requireUnwinding(adminDone, "the administrator's queries never ran")
          check uidIn(adminDir / "uid") == daemonUid               # U

          let adminExport = readJson(adminDir / "stats-export.json")
          check strOf(adminExport, "scope_applied") == "host"       # C1
          check elemsOf(adminExport, "rows").anyIt(
            strOf(it, "command_stats_id") == ADoneKey and
            intOf(it, "owner_uid") == aUid)

          let adminSizing = readNdjson(adminDir / "sizing-export.ndjson")
          let adminHeader = sizingHeader(adminSizing)               # C2
          check adminHeader.kind == JObject
          if adminHeader.kind == JObject:
            check strOf(adminHeader{"query"}, "scope") == "host"
          check ADoneKey in exportedExecutionKeys(adminSizing)

          let adminLeases =                                         # C3
            elemsOf(readJson(adminDir / "leases.json"), "leases")
          check not adminLeases.anyIt(it.isOtherOwner)
          check adminLeases.anyIt(strOf(it, "command_stats_id") == AHeldKey and
            intOf(it, "session_id") == aSession)
          check elemsOf(readJson(adminDir / "explain-a.json"), "leases").anyIt(
            strOf(it, "command_stats_id") == AHeldKey)
          check elemsOf(readJson(adminDir / "sessions.json"), "sessions").anyIt(
            strOf(it, "session_group") == AGroup)
          check elemsOf(readJson(adminDir / "pressure.json"), "groups").anyIt(
            strOf(it, "name") == AGroup and intOf(it, "owner_uid") == aUid)
          let adminExportErr = rawText(adminDir / "export.txt.err")
          check "does not ship to the fleet store" in adminExportErr
          check "only a host administrator" notin adminExportErr
          check elemsOf(readJson(adminDir / "estimates.json"),     # C4
            "estimates").anyIt(strOf(it, "scope") == "session:" & ASession and
            strOf(it, "command_stats_id") == ATaughtKey)
          check elemsOf(readJson(adminDir / "topology.json"), "pools").anyIt(
            strOf(it, "name") == APool and strOf(it, "owner") == $aUid)
          check APool in rawText(adminDir / "leases.json")
        finally:
          writeFile(releaseFlag, "release\n")
          if not aBuild.isNil:
            stopBuild(aBuild, 120_000)
            check not aBuild.running
            aBuild.close()
          writeFile(stopFlag, "stop\n")
          stopBuild(daemon, 120_000)
          check not daemon.running
          daemon.close()
          cleanBackgroundWorkDirs()
          try:
            removeDir(root)
            removeDir(toolDir)
          except OSError:
            # Anything a build user left is that user's; do not fail the
            # clause over cleanup.
            discard
