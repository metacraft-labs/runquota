## A client that reads its answers slowly delays only itself.
##
## THE RULE. The daemon decides under one lock and writes the answers after
## releasing it. A client whose answers wait to be read holds up its own next
## request and nothing else:
##
## * while one client reads nothing, other clients are answered and served;
## * a client that leaves an answer unread for the answer timeout is
##   disconnected, and its sessions end as those of any client that went
##   away: a grant decided for it and never read goes back at once;
## * the answers of a client that reads late arrive whole and in the order of
##   its requests.
##
## Mutations: writing under the lock again fails the first case; writing
## without the timeout fails the second, whose grant is then never given
## back; reading the next request before the answers are written fails the
## third.
##
## NO MOCKS. A real private `runquotad` on a scratch socket with one CPU, the
## ordinary client library for the slow client, and the shipped CLI for the
## others. The timeout is shortened through `RUNQUOTA_ANSWER_TIMEOUT_MS`.
## ISOLATION: `private_daemon_fixture`'s fresh 0700 directory and private
## endpoint policy; only processes this file started are signalled.

when defined(posix):
  import std/[monotimes, os, strtabs, strutils, times, unittest]

  import daemon_binary
  import private_daemon_fixture
  import runquota_client
  import runquota_core
  import runquota_ipc
  import runquota_protocol

  const
    TimeoutMillis = 4_000
    MostRequests = 200_000
      ## Far more than the socket buffers of any host hold answers for.

  proc millisSince(began: MonoTime): int64 =
    (getMonoTime() - began).inMilliseconds

  proc readNothing(client: var RunQuotaClient): bool =
    ## Ask for status until neither side can take any more, reading nothing.
    ## True only when a request could not be written: this client's buffer of
    ## answers is full then, and the daemon waits to write the next one.
    for _ in 1 .. MostRequests:
      inc client.nextRequestId
      var why: Diagnostic
      if client.connection.writeFrame(encodeFrame(rqStatusRequest,
          FrameFlagRequest, client.nextRequestId, ""), why,
          timeoutMs = 300) != frameWritten:
        return true

  proc leaseStates(env: StringTableRef): string =
    cli(env, ["leases", "--json"]).output

  template withDaemon(answerTimeoutMillis: int; body: untyped) =
    let root {.inject.} = scratchDir("rqslowread")
    let socket {.inject.} = root / "d.sock"
    let env {.inject.} = privateEnv(socket)
    let daemonEnv = privateEnv(socket)
    daemonEnv["RUNQUOTA_ANSWER_TIMEOUT_MS"] = $answerTimeoutMillis
    putEnv("RUNQUOTA_ENDPOINT_SCOPE", "private")
    let daemon = launchOwned(root, socket, daemonEnv,
      daemonArgs(root, socket, ["--cpu-milli", "1000",
        "--memory-bytes", $(8'u64 * 1024 * 1024 * 1024)]))
    defer:
      daemon.stopOwned()
      removeDir(root)
    body

  suite "a slow reader delays only itself":
    test "others are answered and served while one client reads nothing":
      withDaemon(60_000):
        var slow = connect(unixEndpoint(socket))
        defer: slow.close()
        check slow.readNothing()
        for _ in 1 .. 5:
          let began = getMonoTime()
          check cli(env, ["daemon", "status"]).code == 0
          check began.millisSince() < 5_000
        # Granted, run and released, twice: with one CPU the second run needs
        # the first one's release.
        for _ in 1 .. 2:
          let began = getMonoTime()
          let ran = cli(env, ["run", "--width", "1", "--mem", "1MiB",
            "--stats-key", "beside-slow", "--", "/bin/sh", "-c",
            "echo beside-ran"])
          check ran.code == 0
          check "beside-ran" in ran.output
          check began.millisSince() < 10_000

    test "a grant its client never read goes back":
      withDaemon(TimeoutMillis):
        var holder = connect(unixEndpoint(socket))
        defer: holder.close()
        var holding = holder.registerSession("holder", "0.1.0")
        var held = holding.requestLease(resourceRequest("held",
          milliCpu(1000), bytes(1024'u64 * 1024)))
        check held.active
        var slow = connect(unixEndpoint(socket))
        defer: slow.close()
        var waiting = slow.registerSession("slow", "0.1.0")
        let offered = waiting.offerCandidates([LeaseCandidate(
          clientCandidateId: 1'u64, label: "never-read",
          resources: resourceVector(milliCpu(1000), bytes(1024'u64 * 1024)),
          priority: priorityNormal, purpose: leasePurposeWork)])
        check offered.len == 1
        check "\"state\":\"queued\"" in env.leaseStates()
        check slow.readNothing()
        # The holder ends, and the waiting client is granted the CPU: it is
        # charged for a lease it does not know of.
        held.release()
        check "\"state\":\"granted\"" in env.leaseStates()
        # Once it is disconnected the lease is gone, and others run.
        let began = getMonoTime()
        while "never-read" in env.leaseStates() and
            began.millisSince() < 6 * TimeoutMillis:
          sleep(50)
        check "never-read" notin env.leaseStates()
        let ran = cli(env, ["run", "--width", "1", "--mem", "1MiB",
          "--stats-key", "after-slow", "--", "/bin/sh", "-c",
          "echo after-ran"])
        check ran.code == 0
        check "after-ran" in ran.output

    test "late answers arrive whole and in order":
      withDaemon(60_000):
        var late = connect(unixEndpoint(socket))
        defer: late.close()
        const Asked = 200'u64
        let first = late.nextRequestId + 1
        for i in 0'u64 ..< Asked:
          inc late.nextRequestId
          # Short and long answers mixed, so a reordering shows.
          if i mod 3 == 0:
            late.connection.sendFrame(encodeFrame(rqStatusRequest,
              FrameFlagRequest, late.nextRequestId, ""))
          else:
            late.connection.sendFrame(encodeFrame(rqInspectionRequest,
              FrameFlagRequest, late.nextRequestId,
              encodeInspectionRequest(InspectionRequestMessage(
                subject: "observations", sessionId: sessionId(0)))))
        sleep(300)
        for i in 0'u64 ..< Asked:
          var answer: RqspFrame
          var why: Diagnostic
          check late.connection.receiveFrame(answer, why, timeoutMs = 10_000)
          check answer.header.requestId == first + i
          check answer.header.messageKind ==
            (if i mod 3 == 0: rqStatusResponse else: rqInspectionResponse)
else:
  echo "t_a_slow_reader_delays_only_itself: SKIPPED (POSIX sockets; a named " &
    "pipe's writes have no time limit)"
