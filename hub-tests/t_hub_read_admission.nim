## The reads in flight are bounded, for the hub, each bearer and each class.
## The read routes are the stats reads (`/v1/stats/top`, `/v1/stats/export`)
## and the benchmark reads (`/v1/bench/baseline`, `/v1/bench/history`).
##
## The hub answers every request on one event loop, and ingest runs there one
## at a time: that is how the hub keeps a single writer. A read runs several
## ClickHouse statements, each allowed up to 30 s, so a read answered on that
## loop would hold every ingest behind it, and a reader asking in a loop could
## hold the hub indefinitely. Reads are answered by a small fixed pool of
## worker threads instead, the reads in flight are capped for the whole hub,
## for each bearer and for each class of bearer, and a read over a cap is
## refused at once (`503 refused-busy`, with `Retry-After`) rather than
## queued. The hub and its helpers are `support/read_hub`.
##
## WHAT IS GUARDED, AND THE MUTATION EACH CASE IS KNOWN TO FAIL UNDER.
##
## * Made-up tokens hold one place at most: a reader token's form needs
##   lowercase hex digits; and while a read of a never-issued token of the
##   reader form is in flight (held: the test stops ClickHouse with SIGSTOP
##   for a few seconds), another never-issued reader token and a made-up
##   host token are refused at once, while a known reader is admitted and
##   answers 200 once the server runs again. Mutation: the unverified cap
##   dropped.
## * OIDC reads share two places: two fresh OIDC read tokens, as two CI
##   jobs would hold, read at once and are both answered 200; with those in
##   flight a third token (one answered 200 a moment before) and a forged
##   JWT are refused at once, while a known reader is still admitted.
##   Mutations: the OIDC class's cap dropped; an OIDC token's digest kept
##   among the known readers after a 200.
## * A reader is known from a restarted hub's first request: right after a
##   restart, two slow reads of one reader at once are both admitted, as a
##   known reader's are. Mutation: the known set not seeded from the
##   registry at start.
## * The CLI asks a busy hub again: with a reader's two places held,
##   `fleet_reader.fleetGet` is refused `refused-busy`, waits out each
##   `Retry-After` and is answered 200 once a place frees. Mutation: no
##   retry.
## * The hub-wide cap: with `hubWideCap` slow reads in flight, from two
##   readers, a third reader's read is refused at once: 503, outcome
##   `refused-busy`, a `Retry-After`, and counted under
##   `runquota_hub_reads_total` by route and outcome, never by reader. The
##   reads in flight then all answer 200, and a read after them is admitted.
##   Mutation: the hub-wide check dropped.
## * The per-reader cap: with `perReaderCap` slow reads of one reader in
##   flight, that reader's next read is refused at once, while another
##   reader's read is admitted and answers 200. Mutation: the per-reader
##   check dropped.
## "AT ONCE" is measured against the read held in flight: a refusal must
## arrive before that read is answered, and within a quarter of a slowed
## read's `minimumSlowSeconds`, so a loaded host does not make the case
## flaky but a refusal that waited for a place still fails it.
##
## Every case starts with one fast read per reader, so the readers are
## known to the hub (`read_workers`, THREE CLASSES) before the caps under
## test are reached. Checkpoints are 5 minutes apart, so none falls inside
## a case: a checkpoint written while ClickHouse is stopped would hold the
## event loop.
##
## HOW A READ IS MADE SLOW, AND WHY THAT IS NOT A MOCK. Once the hub has
## created its schema, the test renames the export view and puts a view of
## the same name in its place that selects everything from it, behind a
## WHERE clause whose subquery sleeps 2 s on each of six rows, one row per
## block (ClickHouse lets a block sleep at most 3 s). The hub runs its own,
## unchanged
## statement against the real server, which simply takes longer to answer it,
## as a server under a large store would. Nothing in the hub is replaced or
## compiled differently. The benchmark cases slow `v_fleet_names` the same
## way (about 12 s), a view the benchmark statement joins.
##
## THE OIDC TOKEN is the hub's real verification against keys the test
## controls: an RSA key from `openssl`, the JWKS document the hub fetches
## through a `file://` URL (`--oidc-jwks-url`), an RS256 signature
## (`support/bench_tokens`, shared with the benchmark tests).
##
## SEVERAL LOOPBACK ADDRESSES. The hub reads at most two requests at once from
## one address, and the caps under test are above that, so the clients bind
## 127.0.0.2, 127.0.0.3, ... (all loopback on Linux, where the hub runs).
##
## NO MOCKS: the built `runquota-hubd` (`build/bin/runquota-hubd`, built by
## `run_tests.sh` from apps/hub-entrypoints.txt), a real ClickHouse server,
## real HTTP over loopback, an artifact from the observation store's export.

import std/[json, os, osproc, posix, strutils, unittest]

import runquota_cli_support/fleet_reader
import runquota_core/jwt
import runquota_fleet_hub
import support/[bench_tokens, read_hub]

suite "the hub's read admission":
  var h: ReadHub
  setup:
    h = openReadHub()
  teardown:
    h.closeReadHub()

  test "a made-up token holds one place at most":
    check not isReaderTokenForm(readerTokenPrefix & repeat('z', 64))
    check not isReaderTokenForm(readerTokenPrefix & repeat('A', 64))
    check isReaderTokenForm(h.alice)
    let neverIssued = readerTokenPrefix & repeat('0', 64)
    let otherMadeUp = readerTokenPrefix & repeat('1', 64)
    let hostForm = "rqfh_" & repeat('2', 64)
    let pid = Pid(h.ch.process.processID)
    doAssert posix.kill(pid, SIGSTOP) == 0
    proc race(): Future[(Answer, Answer, Answer, Answer, MonoTime,
                         MonoTime)] {.async.} =
      # Held: the worker's registry lookup waits for the stopped h.server.
      let held = exchange("127.0.0.2", h.port,
        readRequest(neverIssued, topPath))
      await sleepAsync(1000)
      let sent = getMonoTime()
      let second = await exchange("127.0.0.3", h.port,
        readRequest(otherMadeUp, topPath))
      let host = await exchange("127.0.0.3", h.port,
        readRequest(hostForm, topPath))
      let real = exchange("127.0.0.4", h.port, readRequest(h.alice, topPath))
      await sleepAsync(2000)
      let resumed = getMonoTime()
      doAssert posix.kill(pid, SIGCONT) == 0
      return (await held, second, host, await real, sent, resumed)
    let (held, second, host, real, sent, resumed) = waitFor race()
    report("another made-up reader token's read",
      seconds(sent, second.finished), second)
    checkpoint describe("the held made-up read", held)
    checkpoint describe("another made-up reader token", second)
    checkpoint describe("a made-up host token", host)
    checkpoint describe("a known reader", real)
    for refused in [second, host]:
      check refused.status == 503
      check refused.outcomeOf == "refused-busy"
      check refused.finished < resumed
      check seconds(sent, refused.finished) < atOnceSeconds
    # Admitted, so it waited for the h.server like the held read.
    check real.status == 200
    check resumed < real.finished
    check held.status == 401

  test "OIDC reads share two places and leave the rest to known readers":
    let answered = h.oidcToken("answered")
    let jobA = h.oidcToken("job-a")
    let jobB = h.oidcToken("job-b")
    let forged = base64UrlEncode($(%*{"alg": "RS256", "kid": "k1",
      "typ": "JWT"})) & "." & base64UrlEncode($(%*{"iss": githubIssuer})) &
      "." & base64UrlEncode("not a signature")
    # Answered 200 once: it must stay an OIDC read all the same.
    let first = waitFor exchange("127.0.0.2", h.port,
      readRequest(answered, historyPath))
    checkpoint describe("the first OIDC read", first)
    check first.status == 200
    h.db.slowTheFleetNamesView()
    proc race(): Future[(seq[Answer], Answer, Answer, Answer, MonoTime)] {.
        async.} =
      let a = exchange("127.0.0.2", h.port, readRequest(jobA, historyPath))
      let b = exchange("127.0.0.3", h.port, readRequest(jobB, historyPath))
      await sleepAsync(1000)
      let sent = getMonoTime()
      let third = await exchange("127.0.0.4", h.port,
        readRequest(answered, historyPath))
      let fake = await exchange("127.0.0.4", h.port,
        readRequest(forged, historyPath))
      # A known reader's read that needs no slowed view: refused for its
      # parameter after it was admitted and authorized.
      let real = await exchange("127.0.0.5", h.port,
        readRequest(h.alice, topPath & "?limit=0"))
      return (@[await a, await b], third, fake, real, sent)
    let (jobs, third, fake, real, sent) = waitFor race()
    report("a third OIDC read", seconds(sent, third.finished), third)
    checkpoint describe("a third OIDC read", third)
    checkpoint describe("a forged JWT", fake)
    checkpoint describe("a known reader", real)
    for refused in [third, fake]:
      check refused.status == 503
      check refused.outcomeOf == "refused-busy"
      check seconds(sent, refused.finished) < atOnceSeconds
    check real.status == 400
    check real.outcomeOf == "refused-parameter"
    for i, job in jobs:
      checkpoint describe("OIDC job " & $i, job)
      check job.status == 200
      check third.finished < job.finished

  test "a reader is known from a restarted hub's first request":
    h.stopHub()
    h.startHub()
    # The restart's schema replaced the slowed export view; slow it again.
    discard h.db.execute("DROP VIEW IF EXISTS v_execution_export_fast")
    h.db.slowTheExportView()
    proc both(): Future[seq[Answer]] {.async.} =
      let a = exchange("127.0.0.2", h.port, readRequest(h.alice))
      let b = exchange("127.0.0.2", h.port, readRequest(h.alice))
      return @[await a, await b]
    for i, answer in waitFor both():
      checkpoint describe("read " & $i, answer)
      check answer.status == 200

  test "the CLI asks a busy hub again":
    var held: seq[Future[Answer]] = @[]
    for _ in 0 ..< perReaderCap:
      held.add(exchange("127.0.0.2", h.port, readRequest(h.alice)))
    waitFor sleepAsync(1000)
    let started = getMonoTime()
    let reply = fleetGet("http://127.0.0.1:" & $h.port.int, topPath, [],
      h.alice)
    let took = seconds(started, getMonoTime())
    echo "    timing: the CLI's read of a busy hub: ",
      formatFloat(took, ffDecimal, 3), " s, ", reply.httpStatus
    checkpoint $reply.httpStatus & " " & reply.body & " " & reply.failure
    check reply.httpStatus == 200
    check took >= atOnceSeconds
    for f in held:
      check (waitFor f).status == 200
    let metrics = waitFor exchange("127.0.0.5", h.port,
      "GET /metrics HTTP/1.1\r\nHost: hub\r\n\r\n")
    check "runquota_hub_reads_total{route=\"" & topPath &
      "\",outcome=\"refused-busy\"}" in metrics.body

  test "a read over the hub-wide cap is refused at once":
    proc race(): Future[(Answer, MonoTime, seq[Answer])] {.async.} =
      var inFlight: seq[Future[Answer]] = @[]
      for i in 0 ..< hubWideCap:
        # Two readers, each within its own cap, from two addresses.
        let (source, token) =
          if i < perReaderCap: ("127.0.0.2", h.alice) else: ("127.0.0.3", h.bob)
        inFlight.add(exchange(source, h.port, readRequest(token)))
      await sleepAsync(1000)
      let sent = getMonoTime()
      let refused = await exchange("127.0.0.4", h.port, readRequest(h.carol))
      var answers: seq[Answer] = @[]
      for f in inFlight:
        answers.add(await f)
      return (refused, sent, answers)
    let (refused, sent, answers) = waitFor race()
    report("a read over the hub-wide cap", seconds(sent, refused.finished),
      refused)
    checkpoint describe("over the cap (" & $seconds(sent, refused.finished) &
      " s)", refused)
    check refused.status == 503
    check refused.outcomeOf == "refused-busy"
    check "\r\nretry-after: " in refused.head
    check seconds(sent, refused.finished) < atOnceSeconds
    for i, answer in answers:
      checkpoint describe("in flight " & $i, answer)
      check answer.status == 200
      check refused.finished < answer.finished
    # The places came back: the next read is admitted.
    let after = waitFor exchange("127.0.0.4", h.port, readRequest(h.carol))
    checkpoint describe("after", after)
    check after.status == 200
    let metrics = waitFor exchange("127.0.0.5", h.port,
      "GET /metrics HTTP/1.1\r\nHost: hub\r\n\r\n")
    check metrics.status == 200
    check "runquota_hub_reads_total{route=\"" & exportPath &
      "\",outcome=\"refused-busy\"} 1" in metrics.body
    for name in ["alice", "bob", "carol"]:
      check name notin metrics.body

  test "a reader over its own cap is refused at once, another is not":
    proc race(): Future[(Answer, MonoTime, Answer, seq[Answer])] {.async.} =
      var inFlight: seq[Future[Answer]] = @[]
      for _ in 0 ..< perReaderCap:
        inFlight.add(exchange("127.0.0.2", h.port, readRequest(h.alice)))
      await sleepAsync(1000)
      let sent = getMonoTime()
      let refused = await exchange("127.0.0.3", h.port, readRequest(h.alice))
      let other = await exchange("127.0.0.4", h.port, readRequest(h.bob))
      var answers: seq[Answer] = @[]
      for f in inFlight:
        answers.add(await f)
      return (refused, sent, other, answers)
    let (refused, sent, other, answers) = waitFor race()
    report("a read over its reader's cap", seconds(sent, refused.finished),
      refused)
    checkpoint describe("the same reader again (" &
      $seconds(sent, refused.finished) & " s)", refused)
    checkpoint describe("another reader", other)
    check refused.status == 503
    check refused.outcomeOf == "refused-busy"
    check "\r\nretry-after: " in refused.head
    check seconds(sent, refused.finished) < atOnceSeconds
    check other.status == 200
    check parseJson(other.body)["extensionRows"].len > 0
    for i, answer in answers:
      checkpoint describe("in flight " & $i, answer)
      check answer.status == 200
