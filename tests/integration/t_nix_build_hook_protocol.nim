## `runquota nix-build-hook` against its own protocol, with this test as the
## nix-daemon worker: it starts the shipped hook, writes the settings
## preamble and `try` requests in Nix's wire format, holds the derivations'
## output locks itself, and reads the replies. A real private `runquotad`
## admits the leases.
##
## WHAT IS UNDER TEST, and why it needs no nix-daemon: the properties below
## are about what the hook does with its input, which a real worker cannot
## be made to send (an over-long setting, a list that cannot be followed) or
## cannot be made to send at a chosen moment (a `try` after a holder gave its
## grant back). `t_nix_daemon_builds_within_budget` covers a real daemon.
##
## * `secrets_never_leave_the_hook` -- the preamble carries credentials
##   (`access-tokens`, `netrc-file`) and the hook's own environment carries
##   a token, a `NIX_CONFIG` and a session group; none of them appears in
##   anything the hook writes, nor in a holder's command line or
##   environment, which holds only the RunQuota endpoint variables. The
##   lease is held while the worker (this test) holds the output lock and
##   given back when it lets go, and the holder then exits. Mutations that
##   fail it: a holder environment copied from the hook's (the holder then
##   carries `GITHUB_TOKEN` and `NIX_CONFIG`); a hook that never takes a
##   lease.
## * `every_try_is_answered_in_bound` -- an over-long derivation path, a
##   derivation that cannot be read, a worker with no build slot, and
##   finally a request that cannot be parsed are
##   each answered (`# decline`, `# postpone`, `# decline-permanently`) within
##   `ReplyBoundMillis`, and when the hook stops, the holder it had queued
##   stops with it. Mutation that fails it: a hook that stops without
##   answering a request it cannot parse.
## * `max_jobs_zero_is_declined_not_postponed` -- with `max-jobs = 0` no
##   local build will ever happen, so the hook declines at once and starts
##   no holder. Mutation that fails it: a hook that postpones (forever).
## * `a_grant_given_back_is_not_built_on` -- a holder whose grant was not
##   claimed in time gives it back and exits; the next `try` must not
##   `# decline` (the build would run on a lease nobody holds) but postpone,
##   and the one after gets a fresh lease. Mutation that fails it: claiming
##   without the holder's confirmation.
##
## NO MOCKS. The hook, its holders and the daemon are the shipped binaries;
## the worker is this process, writing exactly what Nix's `HookInstance` and
## `DerivationBuildingGoal::tryBuildHook` write.
##
## * `a_queued_holder_dies_with_a_killed_hook` -- the worker kills the hook
##   while one holder is claimed and one queued: the queued one dies and
##   its request leaves the daemon's queue, the claimed one stays until the
##   worker lets go. Mutation that fails it: a watcher that ignores its
##   hook's pipe closing.
## * `a_stopped_queued_holder_is_still_ended_with_its_hook` -- a queued
##   lease holder its requester stopped (SIGSTOP) is still ended when the
##   hook stops, and its request leaves the queue. Mutation that fails it:
##   a hook that kills the watcher but not its process group.
## * In `every_try_is_answered_in_bound` the queue is empty once the hook
##   has stopped; a lease holder that does not notice its watcher
##   was killed stays queued, and fails it.
## * `a_holder_releases_within_its_probes_of_the_lock_going_free` -- once
##   the worker (this test) lets go of a claimed build's lock, the holder
##   ends and the daemon shows no lease within `ReleaseBoundMillis`; and by
##   the holder's own account, which the hook passes to the client's
##   talkative log, it released once, after exactly three free probes,
##   within `HolderDecisionBoundMillis` of the first. Mutations that fail
##   it: a watcher that never sees the lock go free; `ReleaseMisses = 6`
##   (it reports six probes).
## * `a_holder_that_cannot_see_the_locks_warns_then_gives_the_lease_back`
##   (Linux) -- the worker (this process) makes itself non-dumpable, so the
##   watcher, this user's in an unprivileged test, cannot read its `fd` and
##   `fdinfo`: the client is told once, through the hook's next try, and
##   the lease goes back after the bound with a second warning, though the
##   lock is still held. TEST-ONLY KNOB, JUSTIFIED: the hook's environment
##   variable `UnknownReleaseEnvVar` shortens the bound from 30 s to 2 s
##   (the holder clamps it to [1 s, 30 s], and only the daemon's own
##   environment, which no client sets, can carry it). Mutations that fail
##   it: no warning; an unknown probe counted as held forever.
## * `a_holder_whose_hook_is_gone_still_gives_the_lease_back` (Linux) -- the
##   same after the worker killed the hook: the lease holder's warning goes
##   to a pipe nobody reads, and it must survive that (SIGPIPE ignored) to
##   give its lease back. The Nim runtime already ignores SIGPIPE at start
##   (`system/excpt.nim`, unless built `-d:nimLegacySigpipeHandler`); the
##   holder's own `signal(SIGPIPE, SIG_IGN)` keeps that true whatever the
##   build. Mutation that fails it: the holder setting SIGPIPE to SIG_DFL.
## * `a_late_claim_confirmation_leaves_no_lease` and
##   `a_very_late_claim_confirmation_leaves_no_lease` -- holders that
##   confirm a claim 600 ms or 3 s late (the test-only hook variable
##   `RUNQUOTA_NIX_HOOK_TEST_CLAIM_DELAY_MILLIS`, which only the daemon's
##   environment can carry, clamped to 5 s; the hook warns the client
##   while it is set) are killed by the hook and the build postponed; no
##   lease is ever starting, running or supervisor-lost, and none is left
##   once the hook stops. Positive control: the hook's talkative
##   "confirmation late, postponed" line, at least twice. Mutation that
##   fails them: a holder marking its lease as the build's before its
##   watcher saw the lock held (the killed holder then leaves a
##   supervisor-lost lease).
## * `a_late_holder_killed_after_it_confirmed_leaves_no_lease` -- the hook
##   kills a late holder 900 ms after giving up on it
##   (`RUNQUOTA_NIX_HOOK_TEST_KILL_DELAY_MILLIS`, test-only, clamped to
##   5 s; the hook's warning that it applies it is asserted), after the
##   holder confirmed and its watcher saw the lock held:
##   still no lease, because the watcher says `held` only once the hook has
##   written it `confirmed`, which a hook that gives up never does.
##   Mutation that fails it: a watcher that says `held` without
##   `confirmed`.
## * `a_lease_is_marked_the_builds_only_once_its_lock_is_seen` (Linux) --
##   while the worker cannot be looked at, a claimed lease stays granted;
##   it becomes running once a probe sees the lock held.
## * `a_stopped_runquotad_does_not_hold_up_a_claim` -- with the daemon
##   stopped (SIGSTOP to the daemon this test started; resumed after), a
##   granted holder still confirms its claim and the build is declined.
##   Mutation that fails it: confirming after the daemon calls.
## * `a_hook_with_a_bad_test_knob_still_admits` -- a test-only bound that
##   is not a number is ignored by the hook, not passed on to holders that
##   would refuse it. Mutation that fails it: the hook passing it as is.
##
## ISOLATION. A private `runquotad` on a socket in a fresh 0700 scratch
## directory. Only the hook and the daemon this test started are signalled,
## by their `Process`; holders are the hook's children and are only
## observed (read-only: `/proc` on Linux, `libproc` and `KERN_PROCARGS2` on
## darwin, `tests/support/process_listing`), never signalled but for the
## one SIGSTOP of the stopped-holder case. The scratch
## directory is removed at the end.
##
## Linux and darwin, like the hook's requester lookup and release probe. A
## holder is two processes, the watcher the hook starts and the lease
## holder it forks; the secrets case checks both, and the cases that end
## with no holder left look for either.

when defined(linux) or defined(macosx):
  import std/[json, monotimes, os, osproc, posix, streams, strtabs, strutils,
    times,
    unittest]

  import daemon_binary
  import private_daemon_fixture
  import process_listing
  import runquota_cli_support/nix_hook

  const
    SettingSecret = "github.com=rqtest-setting-secret-4f1c"
    EnvSecret = "rqtest-env-secret-9b2e"
    ReplyBoundMillis = 1500
      ## The hook's own bound is under a second (`RequesterLookupMillis +
      ## ImmediateGrantMillis + ClaimConfirmMillis` plus a process start);
      ## the margin is for a loaded host.
    SpecFreeProbes = 3
      ## The spec's number of consecutive free probes before a release
      ## (Build-Engine § Nix daemon builds under leases, "Release"). A
      ## literal, not the module's `ReleaseMisses`: a holder built with
      ## another number is what the exact check below must catch.
    HolderDecisionBoundMillis = 600
      ## The holder's own account of how long its free probes took, from the
      ## first to the decision: two probe intervals. Reading the worker's
      ## own descriptors costs ~0.1 ms whatever the host's locks, so it
      ## measured 200-203 ms both on a quiet host and beside 3200 locks
      ## dropped and retaken in bulk by 8 processes plus 8 CPU-bound ones
      ## (home-pc, 2026-11-28). The slack beyond that is for a CI runner
      ## whose scheduler delays the watcher's 100 ms sleeps; the exact probe
      ## count (`SpecFreeProbes`) is what catches a holder built with more.
    ReleaseBoundMillis = 1000
      ## From the lock going free to the daemon showing no lease: the
      ## holder's probes, its release round trip and the status query's
      ## start. 228-319 ms under the churn load above.
    LockEx = cint(2)
    LockUn = cint(8)

  proc flockCall(fd: cint; operation: cint): cint {.
    importc: "flock", header: "<sys/file.h>".}

  type
    HookRun = object
      process: Process
      started: bool
      buffer: string
      transcript: seq[string]   ## Every line the hook wrote.

    Fixture = object
      root: string
      rqSocket: string
      rqDaemon: Process
      rqStarted: bool
      hook: HookRun
      hookEnv: StringTableRef   ## Exactly what the hook was started with.
      lockFds: seq[cint]

  proc startDaemon(fixture: var Fixture; cpus: int) =
    fixture.root = scratchDir("rqhook")
    fixture.rqSocket = fixture.root / "rq.sock"
    fixture.rqDaemon = startProcess(daemonPath(),
      env = privateEnv(fixture.rqSocket),
      args = daemonArgs(fixture.root, fixture.rqSocket,
        ["--cpu-milli", $(cpus * 1000),
         "--memory-bytes", $(64'u64 * 1024 * 1024 * 1024)]),
      options = {poStdErrToStdOut})
    fixture.rqStarted = true
    prerequisite awaitSocket(fixture.rqDaemon, fixture.rqSocket),
      startupContext(fixture.rqDaemon, "the private runquotad did not bind")
    createDir(fixture.root / "store")

  proc startHook(fixture: var Fixture; unknownBoundMillis = 0;
                 unknownBoundText = ""; claimDelayMillis = 0;
                 killDelayMillis = 0) =
    ## The hook, with an environment that carries secrets and a session
    ## group of its own, as a daemon's might -- and nothing else of this
    ## process's, so that whatever a holder carries beyond the endpoint
    ## variables could only have come from the hook. (An inherited
    ## `LD_PRELOAD` tracer would otherwise re-inject itself into the
    ## holder's environment at exec time, whatever the hook passed.)
    var env = newStringTable(modeCaseSensitive)
    env["RUNQUOTA_ENDPOINT_SCOPE"] = "private"
    env["RUNQUOTA_SOCKET"] = fixture.rqSocket
    env["GITHUB_TOKEN"] = EnvSecret
    env["NIX_CONFIG"] = "access-tokens = github.com=" & EnvSecret
    env["RUNQUOTA_SESSION"] = "hook-env-group"
    if unknownBoundMillis > 0:
      # The test-only shorter bound on unknown probes (see the header).
      env[UnknownReleaseEnvVar] = $unknownBoundMillis
    elif unknownBoundText.len > 0:
      env[UnknownReleaseEnvVar] = unknownBoundText
    if claimDelayMillis > 0:
      # Test-only: holders confirm a claim this late (see the header).
      env["RUNQUOTA_NIX_HOOK_TEST_CLAIM_DELAY_MILLIS"] = $claimDelayMillis
    if killDelayMillis > 0:
      # Test-only: the hook waits this long before it kills a holder whose
      # confirmation was late (see the header).
      env["RUNQUOTA_NIX_HOOK_TEST_KILL_DELAY_MILLIS"] = $killDelayMillis
    fixture.hookEnv = env
    fixture.hook.process = startProcess(cliPath(), args = [HookVerb, "0"],
      env = env, options = {poStdErrToStdOut})
    fixture.hook.started = true

  proc stop(fixture: var Fixture) =
    ## Never raises: it runs from `defer`.
    for fd in fixture.lockFds:
      discard posix.close(fd)
    fixture.lockFds = @[]
    if fixture.hook.started:
      try:
        if fixture.hook.process.running:
          fixture.hook.process.kill()
          discard fixture.hook.process.waitForExit(10_000)
        fixture.hook.process.close()
      except CatchableError:
        discard
      fixture.hook.started = false
    if fixture.rqStarted: stopOwned(fixture.rqDaemon)
    fixture.rqStarted = false
    if fixture.root.len > 0: removeDir(fixture.root)

  proc send(fixture: var Fixture; data: string) =
    fixture.hook.process.inputStream.write(data)
    fixture.hook.process.inputStream.flush()

  proc preamble(store: string; cores, maxJobs: int): string =
    result = wireU64(1) & wireString("access-tokens") &
      wireString(SettingSecret) &
      wireU64(1) & wireString("netrc-file") &
      wireString("/run/secrets/" & EnvSecret) &
      wireU64(1) & wireString("extra-big") &
      wireString(repeat('z', 2 * 1024 * 1024)) &
      wireU64(1) & wireString("cores") & wireString($cores) &
      wireU64(1) & wireString("max-jobs") & wireString($maxJobs) &
      wireU64(1) & wireString("build-poll-interval") & wireString("1") &
      wireU64(1) & wireString("store") & wireString(store) &
      wireU64(0)

  proc tryRequest(drvPath: string; willing: bool): string =
    wireString("try") & wireU64(if willing: 1 else: 0) &
      wireString("x86_64-linux") & wireString(drvPath) & wireStrings([])

  proc nextReply(fixture: var Fixture; elapsed: var int): string =
    ## The hook's next `# ` reply, with how long it took; every other line
    ## goes to the transcript. "" when none came within twice the bound.
    let started = getMonoTime()
    let fd = cint(fixture.hook.process.outputHandle)
    while true:
      let nl = fixture.hook.buffer.find('\n')
      if nl >= 0:
        let line = fixture.hook.buffer[0 ..< nl]
        fixture.hook.buffer = fixture.hook.buffer[nl + 1 .. ^1]
        fixture.hook.transcript.add(line)
        if line.startsWith("# "):
          elapsed = int((getMonoTime() - started).inMilliseconds)
          return line[2 .. ^1]
        continue
      let left = 2 * ReplyBoundMillis -
        int((getMonoTime() - started).inMilliseconds)
      if left <= 0: return ""
      var fds = [TPollfd(fd: fd, events: POLLIN)]
      if poll(addr fds[0], Tnfds(1), cint(left)) <= 0: continue
      var chunk = newString(4096)
      let got = posix.read(fd, addr chunk[0], chunk.len)
      if got <= 0: return ""
      fixture.hook.buffer.add(chunk[0 ..< got])

  proc ask(fixture: var Fixture; drvPath: string; willing: bool): string =
    ## One `try`, answered within the bound.
    fixture.send(tryRequest(drvPath, willing))
    var elapsed = 0
    result = fixture.nextReply(elapsed)
    check result.len > 0
    check elapsed <= ReplyBoundMillis
    if elapsed > ReplyBoundMillis:
      checkpoint("reply '" & result & "' took " & $elapsed & " ms")

  proc writeDrv(fixture: var Fixture; tag: string): tuple[drv, lock: string] =
    ## A derivation in the hook's `real=` store, and its output's lock file
    ## (which Nix would create; this test, the worker, takes it).
    let drv = "/nix/store/" & repeat('d', 32) & "-" & tag & ".drv"
    let output = "/nix/store/" & repeat('o', 32) & "-" & tag
    writeFile(fixture.root / "store" / extractFilename(drv),
      "Derive([(\"out\",\"" & output & "\",\"\",\"\")],[],[]," &
      "\"x86_64-linux\",\"/bin/sh\",[],[])")
    let lock = fixture.root / "store" / extractFilename(output) & ".lock"
    writeFile(lock, "")
    (drv, lock)

  proc takeLock(fixture: var Fixture; path: string): cint =
    result = posix.open(path.cstring, O_RDWR or O_CLOEXEC)
    prerequisite result >= 0 and flockCall(result, LockEx) == 0,
      "cannot lock " & path
    fixture.lockFds.add(result)

  proc dropLock(fixture: var Fixture; fd: cint) =
    discard flockCall(fd, LockUn)
    discard posix.close(fd)
    var kept: seq[cint] = @[]
    for held in fixture.lockFds:
      if held != fd: kept.add(held)
    fixture.lockFds = kept

  proc granted(fixture: Fixture): int =
    let (code, text) = cli(privateEnv(fixture.rqSocket))
    prerequisite code == 0, "runquota status failed: " & text
    parseJson(text)["capacity"]["host"]["cpu_granted_milli"].getInt()

  proc grantedBecomes(fixture: Fixture; milli: int): bool =
    for _ in 0 ..< 50:
      if fixture.granted() == milli: return true
      sleep(100)
    false

  proc queued(fixture: Fixture): int =
    ## Lease requests the daemon holds in its queue.
    let (code, text) = cli(privateEnv(fixture.rqSocket), ["leases", "--json"])
    prerequisite code == 0, "runquota leases failed: " & text
    for lease in parseJson(text)["leases"]:
      if lease["state"].getStr() == "queued": inc result

  proc claimedLeases(fixture: Fixture): seq[string] =
    ## The leases a holder has marked as its build's (`starting`,
    ## `running`) or that the daemon keeps for a holder that died with
    ## one (`supervisor_lost`); a lease merely granted is not among them.
    let (code, text) = cli(privateEnv(fixture.rqSocket), ["leases", "--json"])
    prerequisite code == 0, "runquota leases failed: " & text
    for lease in parseJson(text)["leases"]:
      let state = lease["state"].getStr()
      if state in ["starting", "running", "supervisor_lost"]:
        result.add(lease["label"].getStr() & " " & state)

  proc queuedBecomesZero(fixture: Fixture): bool =
    ## A queued request whose holder is gone leaves the queue when its
    ## connection closes; one that waits on for nothing does not.
    for _ in 0 ..< 20:
      if fixture.queued() == 0: return true
      sleep(100)
    false

  proc childrenGone(pid: int): bool =
    for _ in 0 ..< 50:
      if childrenOf(pid).len == 0: return true
      sleep(100)
    false

  proc injectedByExec(fixture: Fixture): seq[string] =
    ## The variables the host's exec layer added to the hook beyond the
    ## environment this test gave it (an `LD_PRELOAD` command tracer adds
    ## itself to every process it sees started, whatever its environment).
    ## The same layer adds them to the holder; they are not the hook's to
    ## remove, and the secret check still covers their values.
    for entry in processEnviron(fixture.hook.process.processID):
      let eq = entry.find('=')
      if eq > 0 and not fixture.hookEnv.hasKey(entry[0 ..< eq]):
        result.add(entry[0 ..< eq])

  proc holdsNoSecret(text: string): bool =
    SettingSecret notin text and EnvSecret notin text and
      "rqtest-setting-secret" notin text

  suite "the build hook's protocol":
    test "secrets_never_leave_the_hook":
      var fixture: Fixture
      defer: fixture.stop()
      fixture.startDaemon(cpus = 4)
      fixture.startHook()
      let store = "local?real=" & fixture.root / "store"
      fixture.send(preamble(store, cores = 2, maxJobs = 4))
      let (drv, lock) = fixture.writeDrv("s")
      let lockFd = fixture.takeLock(lock)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(drv, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == 2000
      # The holder: one child of the hook, the watcher; the lease is held by
      # ITS child. Both are checked.
      let holders = childrenOf(fixture.hook.process.processID)
      check holders.len == 1
      var holderProcesses = holders
      for pid in holders:
        let leaseHolders = childrenOf(pid)
        check leaseHolders.len == 1
        holderProcesses.add(leaseHolders)
      when defined(linux):
        # The lease holder (the watcher's child) runs with no_new_privs.
        for pid in holderProcesses[1 .. ^1]:
          let status = readFile("/proc" / $pid / "status")
          check "NoNewPrivs:\t1" in status
      for pid in holderProcesses:
        let argv = processArgv(pid)
        check argv.len > 0
        check holdsNoSecret(argv.join("\0"))
        let environ = processEnviron(pid).join("\0")
        check holdsNoSecret(environ)
        let ambient = injectedByExec(fixture)
        for entry in processEnviron(pid):
          let key = entry[0 ..< max(0, entry.find('='))]
          let allowed = key in HolderEndpointVars or key in SessionVars or
            key in ambient
          check allowed
          if not allowed: checkpoint("the holder got " & key)
        # The daemon's own group is not the requester's.
        check "hook-env-group" notin environ
      # The worker lets go: the lease is given back and the holder exits.
      fixture.dropLock(lockFd)
      check fixture.grantedBecomes(0)
      check childrenGone(fixture.hook.process.processID)
      check noHoldersLeft(fixture.rqSocket)
      # End of the build operation: the hook exits on its own.
      fixture.hook.process.inputStream.close()
      check fixture.hook.process.waitForExit(5000) == 0
      var elapsed = 0
      discard fixture.nextReply(elapsed)   # drain what is left
      for line in fixture.hook.transcript:
        check holdsNoSecret(line)
        check line.startsWith("# ") or line.startsWith("@nix ")

    test "every_try_is_answered_in_bound":
      # THE BUDGET IS ONE BUILD'S WIDTH, ON EVERY HOST. The hook caps a
      # lease at the host's CPUs (`leaseCpusFor`, the cores a build can use),
      # so on a host with fewer than 4 CPUs (GitHub's 3-CPU macOS runner) a
      # `cores = 4` build leased 3000 milli-CPU of a 4000 budget and "takes
      # the whole budget" did not hold. Budget and cores are both this
      # width, so one build takes exactly the whole budget wherever it runs,
      # and every grant below is that width.
      let width = min(4, hostCpuCount())
      var fixture: Fixture
      defer: fixture.stop()
      fixture.startDaemon(cpus = width)
      fixture.startHook()
      let store = "local?real=" & fixture.root / "store"
      fixture.send(preamble(store, cores = width, maxJobs = 4))
      # A derivation path over the bound: declined, unread.
      check fixture.ask("/nix/store/" & repeat('p', 8192) & ".drv",
        willing = true) == "decline"
      # A derivation the hook cannot read: granted, then declined unadmitted.
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask("/nix/store/" & repeat('m', 32) & "-gone.drv",
          willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.grantedBecomes(0)
      # A worker with no free slot: postponed, no holder started.
      check fixture.ask("/nix/store/" & repeat('n', 32) & "-busy.drv",
        willing = false) == "postpone"
      # One build takes the whole budget; a second one queues.
      let (first, firstLock) = fixture.writeDrv("a")
      let firstFd = fixture.takeLock(firstLock)
      for _ in 0 ..< 10:
        answer = fixture.ask(first, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == width * 1000
      let (second, _) = fixture.writeDrv("b")
      check fixture.ask(second, willing = true) == "postpone"
      check childrenOf(fixture.hook.process.processID).len == 2
      # A request that cannot be followed: the hook stops being asked.
      fixture.send(wireString("try") & wireU64(1) & wireString("s") &
        wireString(second) & wireU64(1'u64 shl 40))
      var elapsed = 0
      check fixture.nextReply(elapsed) == "decline-permanently"
      check elapsed <= ReplyBoundMillis
      check fixture.hook.process.waitForExit(5000) == 0
      # Its queued holder stopped with it, and its request left the queue
      # (the hook killed the watcher's group, and the lease holder saw
      # its watcher gone); the claimed one holds on while the worker
      # builds, and lets go when the worker does.
      check fixture.queuedBecomesZero()
      check fixture.granted() == width * 1000
      fixture.dropLock(firstFd)
      check fixture.grantedBecomes(0)
      # Neither holder is left: the queued one stopped with the hook (its
      # watcher's group was killed), the claimed one when the worker let go.
      check noHoldersLeft(fixture.rqSocket)
      for line in fixture.hook.transcript:
        check holdsNoSecret(line)

    test "max_jobs_zero_is_declined_not_postponed":
      var fixture: Fixture
      defer: fixture.stop()
      fixture.startDaemon(cpus = 4)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 1, maxJobs = 0))
      let (drv, _) = fixture.writeDrv("z")
      check fixture.ask(drv, willing = false) == "decline"
      check childrenOf(fixture.hook.process.processID).len == 0

    test "a_grant_given_back_is_not_built_on":
      var fixture: Fixture
      defer: fixture.stop()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      let store = "local?real=" & fixture.root / "store"
      fixture.send(preamble(store, cores = 2, maxJobs = 4))
      # A takes the budget; B queues behind it.
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(a, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      let (b, lockOfB) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      # A ends: B's holder is granted, but the worker has no slot for it
      # until the holder's unclaimed time (2 x poll interval + 1 s) is over.
      fixture.dropLock(aFd)
      let deadline = getMonoTime() + initDuration(milliseconds = 4500)
      while getMonoTime() < deadline:
        check fixture.ask(b, willing = false) == "postpone"
        sleep(300)
      check fixture.grantedBecomes(0)
      # The grant is gone: B must not be declined (it would build on no
      # lease), and the next try leases afresh.
      let bFd = fixture.takeLock(lockOfB)
      check fixture.ask(b, willing = true) == "postpone"
      for _ in 0 ..< 10:
        answer = fixture.ask(b, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == 2000
      fixture.dropLock(bFd)
      check fixture.grantedBecomes(0)

    test "a_queued_holder_dies_with_a_killed_hook":
      var fixture: Fixture
      defer: fixture.stop()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      # A is claimed and holds the budget; B's holder is queued behind it.
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(a, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.queued() == 1
      let withB = holdersOf(fixture.rqSocket).len
      # The worker kills the hook (as it does when its build operation
      # ends); the hook cannot end its holders itself. B's holder dies with
      # it (the watcher sees the hook's
      # pipe close and kills its lease holder), and B's request leaves the
      # queue. A's claimed holder outlives the hook.
      fixture.hook.process.kill()
      discard fixture.hook.process.waitForExit(5000)
      check fixture.queuedBecomesZero()
      check fixture.granted() == 2000
      var remaining = -1
      for _ in 0 ..< 20:
        remaining = holdersOf(fixture.rqSocket).len
        if remaining < withB: break
        sleep(100)
      # A's holder alone: a watcher and its lease holder.
      check remaining == 2
      fixture.dropLock(aFd)
      check fixture.grantedBecomes(0)
      check noHoldersLeft(fixture.rqSocket)

    test "a_stopped_queued_holder_is_still_ended_with_its_hook":
      # The requester can stop its own lease holder (same uid). A stopped
      # holder notices nothing, so the hook itself must end it:
      # that holder is the watcher's child, and killing the watcher alone
      # would leave its request queued for good. THE ONE SIGNAL THIS FILE
      # SENDS TO A PROCESS IT DID NOT START: SIGSTOP to a holder of its own
      # hook, as the requester could; the hook then SIGKILLs it.
      var fixture: Fixture
      defer: fixture.stop()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(a, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      let before = childrenOf(fixture.hook.process.processID)
      let (b, _) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      check fixture.queued() == 1
      var queuedHolder = 0
      for pid in childrenOf(fixture.hook.process.processID):
        if pid notin before: queuedHolder = pid
      require queuedHolder > 0
      # The process holding B's request: the watcher's child.
      var leaseHolder = queuedHolder
      for _ in 0 ..< 20:
        let kids = childrenOf(queuedHolder)
        if kids.len == 1:
          leaseHolder = kids[0]
          break
        sleep(50)
      require leaseHolder != queuedHolder
      require kill(Pid(leaseHolder), SIGSTOP) == 0
      # The hook stops being asked; it ends its queued holder on the way out.
      fixture.send(wireString("try") & wireU64(1) & wireString("s") &
        wireString(b) & wireU64(1'u64 shl 40))
      var elapsed = 0
      check fixture.nextReply(elapsed) == "decline-permanently"
      check fixture.hook.process.waitForExit(5000) == 0
      check fixture.queuedBecomesZero()
      fixture.dropLock(aFd)
      check fixture.grantedBecomes(0)
      check noHoldersLeft(fixture.rqSocket)

    when defined(linux):
      proc setDumpable(on: bool) =
        ## This process is the worker. Not dumpable, its /proc/<pid>/fd and
        ## fdinfo belong to root, and the watcher -- this user's, in an
        ## unprivileged test -- cannot read them: the probe cannot tell.
        proc prctlCall(option: cint; arg2: culong): cint {.
          varargs, importc: "prctl", header: "<sys/prctl.h>".}
        doAssert prctlCall(cint(4), culong(if on: 1 else: 0)) == 0

      proc claimOne(fixture: var Fixture; tag: string): cint =
        let (drv, lock) = fixture.writeDrv(tag)
        result = fixture.takeLock(lock)
        var answer = ""
        for _ in 0 ..< 10:
          answer = fixture.ask(drv, willing = true)
          if answer != "postpone": break
          sleep(200)
        check answer == "decline"
        check fixture.granted() == 2000

      test "a_holder_that_cannot_see_the_locks_warns_then_gives_the_lease_back":
        var fixture: Fixture
        defer:
          setDumpable(true)
          fixture.stop()
        fixture.startDaemon(cpus = 2)
        fixture.startHook(unknownBoundMillis = 2000)
        fixture.send(preamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        discard fixture.claimOne("u")
        # The build goes on (its lock stays held), but its locks can no
        # longer be seen: the client is told, through the hook's next try.
        setDumpable(false)
        sleep(800)
        let (other, _) = fixture.writeDrv("v")
        check fixture.ask(other, willing = false) == "postpone"
        check fixture.granted() == 2000
        var warned = false
        for line in fixture.hook.transcript:
          if "cannot see the build's locks" in line: warned = true
        check warned
        # After the bound (2 s here, 30 s in production) the lease goes back
        # although the lock is still held, with a second warning.
        check fixture.grantedBecomes(0)
        check fixture.ask(other, willing = false) == "postpone"
        var gaveBack = false
        for line in fixture.hook.transcript:
          if "given back" in line and "unadmitted" in line: gaveBack = true
        check gaveBack
        setDumpable(true)
        check noHoldersLeft(fixture.rqSocket)

      test "a_holder_whose_hook_is_gone_still_gives_the_lease_back":
        # The worker kills the hook at the end of its build operation; a
        # claimed holder's warnings then go to a pipe nobody reads. It must
        # survive that write (SIGPIPE ignored) to give its lease back: a
        # holder killed by SIGPIPE leaves its lease to the supervisor-lost
        # policy, held until the worker (this test) exits.
        var fixture: Fixture
        defer:
          setDumpable(true)
          fixture.stop()
        fixture.startDaemon(cpus = 2)
        fixture.startHook(unknownBoundMillis = 2000)
        fixture.send(preamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        discard fixture.claimOne("w")
        fixture.hook.process.kill()
        discard fixture.hook.process.waitForExit(5000)
        setDumpable(false)
        check fixture.grantedBecomes(0)
        setDumpable(true)
        check noHoldersLeft(fixture.rqSocket)

    template lateClaims(delayMillis, tries: int; killDelay = 0) =
      var fixture: Fixture
      defer: fixture.stop()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(claimDelayMillis = delayMillis,
        killDelayMillis = killDelay)
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (drv, lock) = fixture.writeDrv("l")
      discard fixture.takeLock(lock)
      # Every holder confirms `delayMillis` late, past `ClaimConfirmMillis`:
      # every try is postponed, and the hook kills each late holder.
      var answers: seq[string] = @[]
      for _ in 0 ..< tries:
        answers.add(fixture.ask(drv, willing = true))
        sleep(300)
      check "decline" notin answers
      check "postpone" in answers
      # The client is told that the test-only delay is set.
      var warned = false
      var killWarned = false
      var late = 0
      for line in fixture.hook.transcript:
        if "RUNQUOTA_NIX_HOOK_TEST_CLAIM_DELAY_MILLIS" in line: warned = true
        if "RUNQUOTA_NIX_HOOK_TEST_KILL_DELAY_MILLIS" in line:
          killWarned = true
        if "confirmation late, postponed" in line: inc late
      check warned
      # The kill delay is the point of the case that sets it: the hook
      # says it applied it (a misspelt or ignored knob would otherwise
      # leave a test of nothing).
      check killWarned == (killDelay > 0)
      # Positive control: the hook did claim, more than once, and each time
      # gave up on a holder that was still there and killed it (a hook that
      # never claimed would pass every check below).
      checkpoint("late confirmations: " & $late)
      check late >= 2
      # No killed holder's lease was ever tied to the worker: none is
      # starting, running or supervisor-lost, and once the hook has stopped
      # asking, none is left at all.
      check fixture.claimedLeases().len == 0
      fixture.hook.process.inputStream.close()
      discard fixture.hook.process.waitForExit(5000)
      check fixture.grantedBecomes(0)
      check fixture.queuedBecomesZero()
      let left = fixture.claimedLeases()
      checkpoint("leases left: " & $left)
      check left.len == 0

    test "a_late_claim_confirmation_leaves_no_lease":
      lateClaims(600, 6)

    test "a_very_late_claim_confirmation_leaves_no_lease":
      # The review's case: holders 3 s late, 14 tries.
      lateClaims(3000, 14)

    test "a_late_holder_killed_after_it_confirmed_leaves_no_lease":
      # The second review's case: the hook kills a late holder 900 ms
      # after giving up on it (250 ms), by when the holder has confirmed
      # (600 ms; 550 ms of margin for a loaded host, while the try is
      # still answered within `ReplyBoundMillis`) and its watcher has long
      # seen the lock held. The hook never told the watcher `confirmed`, so the
      # lease was never marked.
      lateClaims(600, 6, killDelay = 900)

    when defined(linux):
      test "a_lease_is_marked_the_builds_only_once_its_lock_is_seen":
        # The worker (this test) cannot be looked at (not dumpable), so the
        # watcher's probes cannot tell: the lease, claimed and confirmed,
        # stays granted -- not tied to the worker -- until a probe sees the
        # worker hold the build's lock.
        var fixture: Fixture
        defer:
          setDumpable(true)
          fixture.stop()
        fixture.startDaemon(cpus = 2)
        fixture.startHook()
        fixture.send(preamble("local?real=" & fixture.root / "store",
          cores = 2, maxJobs = 4))
        let (drv, lock) = fixture.writeDrv("h")
        setDumpable(false)
        var answer = ""
        for _ in 0 ..< 10:
          answer = fixture.ask(drv, willing = true)
          if answer != "postpone": break
          sleep(200)
        check answer == "decline"
        sleep(500)
        check fixture.granted() == 2000
        check fixture.claimedLeases().len == 0
        # The worker takes the lock and can be looked at again: the lease
        # becomes the build's.
        let fd = fixture.takeLock(lock)
        setDumpable(true)
        var marked: seq[string] = @[]
        for _ in 0 ..< 30:
          marked = fixture.claimedLeases()
          if marked.len > 0: break
          sleep(100)
        check marked.len == 1 and marked[0].endsWith(" running")
        fixture.dropLock(fd)
        check fixture.grantedBecomes(0)

    test "a_stopped_runquotad_does_not_hold_up_a_claim":
      # A holder confirms its claim before it says anything to runquotad, so
      # a daemon that does not answer (stopped here, SIGSTOP to the daemon
      # this test started) cannot make the confirmation late and postpone
      # the build.
      var fixture: Fixture
      var stopped = false
      defer:
        if stopped: discard kill(Pid(fixture.rqDaemon.processID), SIGCONT)
        fixture.stop()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      # A takes the budget; B's holder queues behind it.
      let (a, lockOfA) = fixture.writeDrv("a")
      let aFd = fixture.takeLock(lockOfA)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(a, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      let (b, lockOfB) = fixture.writeDrv("b")
      check fixture.ask(b, willing = true) == "postpone"
      # A ends; B's holder is granted, and the hook reads that without
      # claiming (the worker has no slot: willing = false).
      fixture.dropLock(aFd)
      var sawGrant = false
      for _ in 0 ..< 20:
        check fixture.ask(b, willing = false) == "postpone"
        if fixture.granted() == 2000 and fixture.queued() == 0:
          sawGrant = true
          break
        sleep(200)
      require sawGrant
      check fixture.ask(b, willing = false) == "postpone"
      # The daemon stops answering; the claim must still be confirmed.
      require kill(Pid(fixture.rqDaemon.processID), SIGSTOP) == 0
      stopped = true
      let bFd = fixture.takeLock(lockOfB)
      check fixture.ask(b, willing = true) == "decline"
      discard kill(Pid(fixture.rqDaemon.processID), SIGCONT)
      stopped = false
      fixture.dropLock(bFd)
      check fixture.grantedBecomes(0)

    test "a_hook_with_a_bad_test_knob_still_admits":
      var fixture: Fixture
      defer: fixture.stop()
      fixture.startDaemon(cpus = 2)
      fixture.startHook(unknownBoundText = "two seconds")
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (drv, lock) = fixture.writeDrv("k")
      let fd = fixture.takeLock(lock)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(drv, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == 2000
      fixture.dropLock(fd)
      check fixture.grantedBecomes(0)

    test "a_holder_releases_within_its_probes_of_the_lock_going_free":
      var fixture: Fixture
      defer: fixture.stop()
      fixture.startDaemon(cpus = 2)
      fixture.startHook()
      fixture.send(preamble("local?real=" & fixture.root / "store",
        cores = 2, maxJobs = 4))
      let (drv, lock) = fixture.writeDrv("r")
      let fd = fixture.takeLock(lock)
      var answer = ""
      for _ in 0 ..< 10:
        answer = fixture.ask(drv, willing = true)
        if answer != "postpone": break
        sleep(200)
      check answer == "decline"
      check fixture.granted() == 2000
      # The holder: the hook's one child (the watcher, which
      # exits once its lease holder has given the lease back).
      let holders = childrenOf(fixture.hook.process.processID)
      check holders.len == 1
      let holder = if holders.len > 0: holders[0] else: 0
      # The build runs a while: the lease stays while the lock is held.
      sleep(1000)
      check fixture.granted() == 2000
      check processLive(holder)
      # The build ends (the worker lets go of the lock).
      let freed = getMonoTime()
      fixture.dropLock(fd)
      var holderMillis = -1
      while int((getMonoTime() - freed).inMilliseconds) < 10_000:
        if not processLive(holder):
          holderMillis = int((getMonoTime() - freed).inMilliseconds)
          break
        sleep(5)
      echo "holder ended ", holderMillis, " ms after its build"
      check holderMillis >= 0 and holderMillis <= ReleaseBoundMillis
      # And the daemon shows the lease gone: loosely, since every status
      # query starts the CLI.
      var gone = -1
      while int((getMonoTime() - freed).inMilliseconds) < 10_000:
        let asked = getMonoTime()
        if fixture.granted() == 0:
          gone = int((asked - freed).inMilliseconds)
          break
        sleep(10)
      echo "lease ended ", gone, " ms after its build"
      check gone >= 0
      check gone <= ReleaseBoundMillis
      # PRECISELY, from the holder's own account, which the hook passes to
      # the client's talkative log once the holder has exited: it gave the
      # lease back once, after exactly the spec's three free probes
      # (`SpecFreeProbes`, a literal: a holder built with more probes is
      # what this must catch), within `HolderDecisionBoundMillis` of the
      # first of them -- no daemon or observer latency in that figure.
      fixture.hook.process.inputStream.close()
      check fixture.hook.process.waitForExit(5000) == 0
      var elapsed = 0
      discard fixture.nextReply(elapsed)   # drain what is left
      var reports: seq[string] = @[]
      for line in fixture.hook.transcript:
        let at = line.find("a lease was given back (")
        if at >= 0:
          reports.add(line[at + "a lease was given back (".len ..
            line.find(')', at) - 1])
      echo "holder reports: ", reports
      check reports.len == 1
      if reports.len == 1:
        let fields = reports[0].splitWhitespace()
        check fields.len == 3 and fields[0] == "free"
        if fields.len == 3:
          check fields[1] == $SpecFreeProbes
          check parseInt(fields[2]) <= HolderDecisionBoundMillis
      check noHoldersLeft(fixture.rqSocket)
