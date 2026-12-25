## A host-lease request made from inside a running lease's own tree, naming
## no parent, is SHOWN as such; nothing about its admission changes.
##
## The outer `runquota acquire` holds the whole 2-CPU budget, and a process
## under its command asks the host for one more CPU with the
## `RUNQUOTA_PARENT_*` variables removed, as a client that does not take
## sub-leases would. It waits behind its own ancestor. The daemon walks the
## requester's ancestors by (pid, start stamp) and answers:
##
## * INSIDE the outer lease in `runquota leases --json` (`inside_lease`), and
##   `self_waits` 1 and `self_waits_total` 1 in `runquota status --json`.
##   Mutation: the walk always answers `not-inside`.
## * CONTROL: the same request from the test itself, which is no descendant
##   of the outer lease, waits the same way and is `not-inside`, and is not
##   counted.
## * UNKNOWN: a request at the end of a 70-deep chain of shells answers
##   `unknown` / `hop-limit` (64 hops), and counts in `self_wait_unknown`,
##   never as `not-inside`. Mutation: no hop limit -- it answers
##   `not-inside`.
## * NO ADMISSION CHANGE: each of them is still queued when looked at; none
##   is refused or granted for its answer.
##
## The waiting detail's sentence is checked in `t_inside_lease_walk`.
##
## NO MOCKS. The shipped CLI, a real private `runquotad` on a scratch socket,
## real processes (`/bin/sh`) and the real `/proc`. Isolation as
## `private_daemon_fixture`'s.

when defined(linux):
  import std/[json, os, osproc, posix, streams, strtabs, strutils, unittest]

  import daemon_binary
  import private_daemon_fixture

  const NoParent = "env -u RUNQUOTA_PARENT_LEASE -u RUNQUOTA_PARENT_CPU_MILLI " &
    "-u RUNQUOTA_PARENT_MEMORY_BYTES "

  proc shellQuote(text: string): string =
    "'" & text.replace("'", "'\\''") & "'"

  proc leaseByLabel(env: StringTableRef; label: string): JsonNode =
    let shown = cli(env, ["leases", "--json"])
    if shown.code != 0:
      return nil
    for lease in parseJson(shown.output)["leases"]:
      if lease{"label"}.getStr == label:
        return lease
    nil

  proc waitForLease(env: StringTableRef; label, state: string): JsonNode =
    for _ in 0 ..< 600:
      let lease = leaseByLabel(env, label)
      if lease != nil and lease{"state"}.getStr == state:
        return lease
      sleep(25)
    nil

  proc shown(node: JsonNode): string =
    ## A member as text, or `absent`: a daemon without the walk sends none.
    if node.isNil: "absent" else: $node

  proc status(env: StringTableRef): JsonNode =
    parseJson(cli(env, ["status", "--json"]).output)

  proc stopPidIn(file: string) =
    if fileExists(file):
      let text = readFile(file).strip
      if text.len > 0:
        discard kill(Pid(parseInt(text)), SIGTERM)

  let root = scratchDir("rqinside")
  let socket = root / "d.sock"
  let env = privateEnv(socket)
  let daemon = launchOwned(root, socket, env,
    daemonArgs(root, socket, ["--cpu-milli", "2000",
      "--memory-bytes", $(8'u64 * 1024 * 1024 * 1024)]))

  suite "a request from inside its own ancestor's lease is shown":
    test "inside the outer lease, a sibling's request is not, and only it counts":
      let innerPid = root / "inner.pid"
      let innerOut = root / "inner.out"
      # The outer lease's command is a shell; the inner client runs one
      # shell below it, so the walk matches at the second hop.
      let inner = "/bin/sh -c " & shellQuote("echo $$ > " &
        shellQuote(innerPid) & "; exec " & NoParent & shellQuote(cliPath()) &
        " acquire --cpu 1000 --mem 64MiB --label inner -- true") & " > " &
        shellQuote(innerOut) & " 2>&1; echo inner-ended"
      let outer = startProcess(cliPath(), env = env, args = ["acquire",
        "--cpu", "2000", "--mem", "64MiB", "--label", "outer", "--",
        "/bin/sh", "-c", inner], options = {poStdErrToStdOut})
      let outerLease = waitForLease(env, "outer", "running")
      check outerLease != nil
      let innerLease = waitForLease(env, "inner", "queued")
      check innerLease != nil
      # The control: the same request from the test process.
      let sibling = startProcess(cliPath(), env = env, args = ["acquire",
        "--cpu", "1000", "--mem", "64MiB", "--label", "sibling", "--",
        "true"], options = {poStdErrToStdOut})
      let siblingLease = waitForLease(env, "sibling", "queued")
      check siblingLease != nil
      if outerLease != nil and innerLease != nil and siblingLease != nil:
        checkpoint "inner: " & shown(innerLease{"inside_lease"})
        checkpoint "sibling: " & shown(siblingLease{"inside_lease"})
        check innerLease{"inside_lease"}{"answer"}.getStr == "inside"
        check innerLease{"inside_lease"}{"lease"}.getBiggestInt ==
          outerLease{"id"}.getBiggestInt
        check siblingLease{"inside_lease"}{"answer"}.getStr == "not-inside"
        let counts = status(env)
        check counts{"self_waits"}.getInt == 1
        check counts{"self_waits_total"}.getInt == 1
        check counts{"self_wait_unknown"}.getInt == 0
        # No admission change: both are still waiting.
        check leaseByLabel(env, "inner"){"state"}.getStr == "queued"
        check leaseByLabel(env, "sibling"){"state"}.getStr == "queued"
      # End the wait: the inner client goes, the outer command ends.
      sibling.terminate()
      discard sibling.waitForExit()
      sibling.close()
      stopPidIn(innerPid)
      let outerText = outer.outputStream.readAll()
      discard outer.waitForExit()
      outer.close()
      checkpoint outerText
      check "inner-ended" in outerText

    test "at the end of a 70-deep chain the answer is unknown: hop-limit":
      let deepPid = root / "deep.pid"
      let deep = root / "deep.sh"
      writeFile(deep, "if [ \"$1\" -gt 0 ]; then /bin/sh \"$0\" " &
        "$(($1 - 1)); exit $?; fi\necho $$ > " & shellQuote(deepPid) &
        "\nexec " & shellQuote(cliPath()) &
        " acquire --cpu 1000 --mem 64MiB --label deep -- true\n")
      let holder = startProcess(cliPath(), env = env, args = ["acquire",
        "--cpu", "2000", "--mem", "64MiB", "--label", "holder", "--",
        "/bin/sh", "-c", "sleep 60"], options = {poStdErrToStdOut})
      check waitForLease(env, "holder", "running") != nil
      let chain = startProcess("/bin/sh", env = env, args = [deep, "70"],
        options = {poStdErrToStdOut})
      let deepLease = waitForLease(env, "deep", "queued")
      check deepLease != nil
      if deepLease != nil:
        checkpoint "deep: " & shown(deepLease{"inside_lease"})
        check deepLease{"inside_lease"}{"answer"}.getStr == "unknown"
        check deepLease{"inside_lease"}{"reason"}.getStr == "hop-limit"
        let counts = status(env)
        check counts{"self_wait_unknown"}.getInt == 1
        check counts{"self_waits"}.getInt == 0
      stopPidIn(deepPid)
      discard chain.waitForExit()
      chain.close()
      holder.terminate()
      discard holder.waitForExit()
      holder.close()

  stopOwned(daemon)
  removeDir(root)

when not defined(linux):
  import ../support/reasoned_skip
  platformUnavailable(
    "t_inside_lease_is_shown", "Linux",
    "the ancestor walk is built for Linux /proc; elsewhere every request answers unknown (stamp-unreadable)")
