## `status` stays quick while requests are being walked.
##
## The `inside_lease` walk runs off the daemon lock, after a short hold that
## copies the running leases' children. So a client asking `status` must not
## wait behind a walk, however long the walk takes. Here eight requests each
## come from the end of a 50-deep chain of shells, so each walk reads about
## 60 hops, while one client asks `status` in a loop. Every answer must come
## within 100 ms. Mutation: the copy held for 200 ms -- `status` waits behind
## it and the bound fails. Every queued request has been walked: none still
## reads `pending`. Mutation: no walk at all.
##
## Whether the walk itself holds the lock is not told by timing (one walk
## takes well under a millisecond); `t_inside_lease_walk` checks it at each
## hop. The bound is the CLI's and the busy host's: on a loaded test host
## the longest answer was 45 to 57 ms, and the same with no walk.
##
## Measured from the outside only: the shipped CLI, the client library and a
## real private `runquotad`, with no member added for the test.

when defined(linux):
  import std/[monotimes, os, osproc, posix, strtabs, strutils, times, unittest]

  import daemon_binary
  import private_daemon_fixture
  import runquota_client
  import runquota_ipc

  const
    Requests = 8
    Depth = 50
    BoundMicros = 100_000'i64

  proc shellQuote(text: string): string =
    "'" & text.replace("'", "'\\''") & "'"

  let root = scratchDir("rqinsidequick")
  let socket = root / "d.sock"
  let env = privateEnv(socket)
  # The client library in THIS process takes the same private policy.
  putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
  let daemon = launchOwned(root, socket, env,
    daemonArgs(root, socket, ["--cpu-milli", "1000",
      "--memory-bytes", $(8'u64 * 1024 * 1024 * 1024)]))

  suite "status while requests are walked":
    test "every status answer comes within 100 ms":
      let holder = startProcess(cliPath(), env = env, args = ["acquire",
        "--cpu", "1000", "--mem", "64MiB", "--label", "holder", "--",
        "/bin/sh", "-c", "sleep 120"], options = {poStdErrToStdOut})
      var running = false
      for _ in 0 ..< 600:
        if "\"state\":\"running\"" in cli(env, ["leases", "--json"]).output:
          running = true
          break
        sleep(25)
      check running
      let deep = root / "deep.sh"
      writeFile(deep, "if [ \"$1\" -gt 0 ]; then /bin/sh \"$0\" " &
        "$(($1 - 1)) \"$2\"; exit $?; fi\necho $$ > \"$2\"\nexec " &
        shellQuote(cliPath()) &
        " acquire --cpu 1000 --mem 64MiB --label deep -- true\n")
      var chains: seq[Process] = @[]
      for i in 1 .. Requests:
        chains.add(startProcess("/bin/sh", env = env, args = [deep, $Depth,
          root / ("deep-" & $i & ".pid")], options = {poStdErrToStdOut}))
      var reader = connect(unixEndpoint(socket))
      var longest = 0'i64
      var asked = 0
      var queued = 0
      let began = getMonoTime()
      while inMilliseconds(getMonoTime() - began) < 20_000:
        let at = getMonoTime()
        discard reader.inspectionJson("status")
        longest = max(longest, inMicroseconds(getMonoTime() - at))
        inc asked
        if asked mod 20 == 0:
          queued = reader.inspectionJson("leases").count(
            "\"state\":\"queued\"")
          if queued >= Requests:
            break
      echo "QUICK status_asked=", asked, " status_longest_us=", longest,
        " queued=", queued
      check queued == Requests
      check longest < BoundMicros
      check "\"reason\":\"pending\"" notin reader.inspectionJson("leases")
      reader.close()
      for i in 1 .. Requests:
        let file = root / ("deep-" & $i & ".pid")
        if fileExists(file):
          let text = readFile(file).strip
          if text.len > 0:
            discard kill(Pid(parseInt(text)), SIGTERM)
      for chain in chains:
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
    "t_inside_lease_status_stays_quick", "Linux",
    "the ancestor walk is built for Linux /proc")
