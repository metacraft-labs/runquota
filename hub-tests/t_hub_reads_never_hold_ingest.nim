## A slow read never holds an ingest, and a read gives up in time.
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
## * THE INSTRUMENT: an export read against the slowed view (below) takes at
##   least `minimumSlowSeconds` on its own and answers 200 with the shipped
##   rows. Without this, an ingest answered "before the read" could merely
##   have raced a fast read. An ingest on its own is timed and printed too,
##   but not bounded: it waits for each table's insert to be flushed, and on
##   a loaded host it was measured at 2 s to 16 s.
## * An ingest sent while a slow read runs is answered 200, BEFORE the read
##   is. The times are printed, but the ingest's is not bounded against the
##   read's: on a loaded host an ingest alone took up to 16 s, and the
##   order of the two answers is what tells a held ingest from a free one.
##   Mutation: reads answered on the event loop again (`route` called for
##   them in `serveHub`).
## * The same for a benchmark read made with a GitHub Actions OIDC read
##   token: verified on a worker (GitHub's keys fetched with `curl`, the
##   signature checked with `openssl`), slow, and answered 200 with the
##   suite's history after an ingest sent while it ran. Mutation: the
##   benchmark routes answered on the event loop again (`serveHub` leaving
##   them to `route`).
## * A read gives up on a ClickHouse that stops answering: with the server
##   stopped (SIGSTOP), a read is answered `503 failed` after its statement
##   timeout of about 35 s, not after the client default of 120 s, and once
##   the server runs again the next read answers 200. Mutation: the read's
##   statement timeout not set. The whole-read deadline (60 s) is not timed
##   separately: it needs a server that answers some statements of a read
##   and stalls on a later one, which nothing here can stage reliably; it
##   is the same mechanism, the remaining time capping each statement.
## * A statement the client gives up on stops on ClickHouse: through the
##   hub's own client with `cancelOnClientClose`, a statement sent
##   read-only, as the read statements are, that outlasts the client's
##   timeout is gone from `system.processes` soon after; THE POSITIVE
##   CONTROL, the same statement without it, is still running. Mutation:
##   the setting not sent.
##
## * A worker whose statement fails answers `503 failed`, as a read on the
##   loop did: when the read's own statement fails, and when authorizing it
##   does (the reader registry is read on the worker too). The failed reads
##   give their places back: as many slow reads as the pool holds are then
##   admitted together and answer 200. Mutation: a place not given back on a
##   failure.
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

import runquota_core/jwt
import runquota_fleet_hub
import support/[bench_tokens, read_hub]

suite "a slow read never holds an ingest":
  var h: ReadHub
  setup:
    h = openReadHub()
  teardown:
    h.closeReadHub()

  test "an ingest is answered while a slow read runs":
    let ingestStarted = getMonoTime()
    let soloIngest = waitFor exchange("127.0.0.3", h.port,
      ingestRequest(h.hostToken, h.artifactBody))
    let ingestAlone = seconds(ingestStarted, soloIngest.finished)
    checkpoint describe("an ingest alone (" & $ingestAlone & " s)",
      soloIngest)
    check soloIngest.status == 200
    let started = getMonoTime()
    let solo = waitFor exchange("127.0.0.2", h.port, readRequest(h.alice))
    let slow = seconds(started, solo.finished)
    report("an ingest alone", ingestAlone, soloIngest)
    report("a slow read alone", slow, solo)
    checkpoint describe("a slow read alone (" & $slow & " s)", solo)
    check solo.status == 200
    check parseJson(solo.body)["extensionRows"].len > 0
    check slow >= minimumSlowSeconds

    proc race(): Future[(Answer, Answer, MonoTime, MonoTime)] {.async.} =
      let readSent = getMonoTime()
      let read = exchange("127.0.0.2", h.port, readRequest(h.alice))
      await sleepAsync(500)
      let ingestSent = getMonoTime()
      let ingest = await exchange("127.0.0.3", h.port,
        ingestRequest(h.hostToken, h.artifactBody))
      return (await read, ingest, readSent, ingestSent)
    let (read, ingest, readSent, ingestSent) = waitFor race()
    report("the read, begun 0.5 s before the ingest",
      seconds(readSent, read.finished), read)
    report("the ingest, sent while the read ran",
      seconds(ingestSent, ingest.finished), ingest)
    checkpoint describe("the read (" & $seconds(readSent, read.finished) &
      " s)", read)
    checkpoint describe("the ingest (" & $seconds(ingestSent,
      ingest.finished) & " s)", ingest)
    check read.status == 200
    check ingest.status == 200
    check ingest.finished < read.finished

  test "an ingest is answered while a slow benchmark read runs":
    h.db.slowTheFleetNamesView()
    let oidc = sign(h.dir, h.signingKey, "k1", %*{"iss": githubIssuer,
      "aud": readAudience, "repository_owner_id": $owner,
      "repository_id": $repoId, "exp": nowMillis() div 1000 + 900})
    let started = getMonoTime()
    let solo = waitFor exchange("127.0.0.2", h.port,
      readRequest(oidc, historyPath))
    let slow = seconds(started, solo.finished)
    report("a slow benchmark read alone", slow, solo)
    checkpoint describe("a slow benchmark read alone", solo)
    check solo.status == 200
    check parseJson(solo.body){"suite"}.getStr == "throughput"
    check slow >= minimumSlowSeconds

    proc race(): Future[(Answer, Answer, MonoTime, MonoTime)] {.async.} =
      let readSent = getMonoTime()
      let read = exchange("127.0.0.2", h.port, readRequest(oidc, historyPath))
      await sleepAsync(500)
      let ingestSent = getMonoTime()
      let ingest = await exchange("127.0.0.3", h.port,
        ingestRequest(h.hostToken, h.artifactBody))
      return (await read, ingest, readSent, ingestSent)
    let (read, ingest, readSent, ingestSent) = waitFor race()
    report("the benchmark read, begun 0.5 s before the ingest",
      seconds(readSent, read.finished), read)
    report("the ingest, sent while the benchmark read ran",
      seconds(ingestSent, ingest.finished), ingest)
    checkpoint describe("the benchmark read", read)
    checkpoint describe("the ingest", ingest)
    check read.status == 200
    check ingest.status == 200
    check ingest.finished < read.finished

  test "a read gives up on a ClickHouse that stops answering":
    let pid = Pid(h.ch.process.processID)
    doAssert posix.kill(pid, SIGSTOP) == 0
    proc stalled(): Future[(Answer, float)] {.async.} =
      let started = getMonoTime()
      let read = exchange("127.0.0.2", h.port, readRequest(h.alice, topPath))
      # The h.server runs again after 50 s whatever happens, so a hub that
      # waited longer still answers and the case ends.
      discard await read.withTimeout(50_000)
      doAssert posix.kill(pid, SIGCONT) == 0
      let answer = await read
      return (answer, seconds(started, answer.finished))
    let (answer, took) = waitFor stalled()
    report("a read with ClickHouse stopped", took, answer)
    checkpoint describe("with ClickHouse stopped", answer)
    check answer.status == 503
    check answer.outcomeOf == "failed"
    check took >= 30.0
    check took < 45.0
    let after = waitFor exchange("127.0.0.2", h.port,
      readRequest(h.alice, topPath))
    checkpoint describe("once it runs again", after)
    check after.status == 200

  test "a statement the client gives up on stops on ClickHouse":
    proc giveUp(cancel: bool; marker: string): string =
      ## Runs a 10 s read-only statement with a 2 s client timeout, then
      ## counts the h.server's queries carrying `marker` 3 s later.
      var client = h.db
      client.timeoutMillis = 2000
      # `when compiles`: so this file also builds, and fails, against a hub
      # that predates the setting.
      when compiles(client.cancelOnClientClose):
        client.cancelOnClientClose = cancel
      expect ClickHouseError:
        # `sum` of the slept column, so the sleeps cannot be optimized
        # away, and nothing is sent until the end.
        # Sent read-only, as the hub's read statements are.
        discard client.execute("SELECT sum(slept), '" & marker & "' FROM " &
          "(SELECT sleepEachRow(1) AS slept FROM numbers(10) SETTINGS " &
          "max_block_size = 1, max_threads = 1) SETTINGS " &
          "max_execution_time = 30", [("readonly", "2")])
      sleep(3000)
      h.db.execute("SELECT count() FROM system.processes WHERE query LIKE " &
        "'%" & marker & "%' AND query NOT LIKE '%system.processes%'").strip()
    check giveUp(false, "rq_probe_kept") == "1"
    check giveUp(true, "rq_probe_cancelled") == "0"

  test "a worker whose statement fails answers 503 and frees its place":
    # The read's own statement fails: its view is gone.
    discard h.db.execute("RENAME TABLE v_execution_export TO v_gone")
    let failed = waitFor exchange("127.0.0.2", h.port, readRequest(h.alice))
    checkpoint describe("the view gone", failed)
    check failed.status == 503
    check failed.outcomeOf == "failed"
    check "v_gone" notin failed.body
    discard h.db.execute("RENAME TABLE v_gone TO v_execution_export")
    # Authorizing it fails: the reader registry is gone.
    discard h.db.execute("RENAME TABLE reader_registry TO reader_registry_gone")
    let unauthorized = waitFor exchange("127.0.0.2", h.port,
      readRequest(h.alice))
    checkpoint describe("the registry gone", unauthorized)
    check unauthorized.status == 503
    check unauthorized.outcomeOf == "failed"
    discard h.db.execute("RENAME TABLE reader_registry_gone TO reader_registry")
    # Every place came back: as many reads as the pool holds, at once.
    proc together(): Future[seq[Answer]] {.async.} =
      var inFlight: seq[Future[Answer]] = @[]
      for i in 0 ..< hubWideCap:
        let (source, token) =
          if i < perReaderCap: ("127.0.0.2", h.alice) else: ("127.0.0.3", h.bob)
        inFlight.add(exchange(source, h.port, readRequest(token)))
      for f in inFlight:
        result.add(await f)
    for i, answer in waitFor together():
      checkpoint describe("together " & $i, answer)
      check answer.status == 200
