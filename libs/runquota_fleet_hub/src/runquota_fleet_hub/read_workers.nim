## The hub's read workers: a small fixed pool of threads that answers every
## read route, so a read never holds the event loop on which `runquota-hubd`
## ingests. The read routes are the stats reads (`read_api`: `GET
## /v1/stats/top`, `GET /v1/stats/export`) and the benchmark reads
## (`bench_read`: `GET /v1/bench/baseline`, `GET /v1/bench/history`).
##
## WHY THREADS. The hub answers every request on one asyncdispatch event loop,
## and ingest runs there one at a time: that is how the hub keeps a single
## writer (ONE WRITER in `ingest`). The ClickHouse client (`clickhouse`) makes
## blocking HTTP requests, and a read makes several, each allowed up to
## `read_api.readTimeoutSeconds`. Answered on the loop, one slow read would
## hold every ingest behind it, and a reader asking in a loop could hold the
## hub indefinitely. So everything a read does that can wait runs on a
## worker (`read_api.handleRead`, `bench_read.handleBenchRead`): its
## ClickHouse statements; authorizing it against the reader registry; and,
## for a benchmark read carrying a GitHub Actions OIDC token, fetching
## GitHub's keys with `curl` when they are due and checking the signature
## with `openssl`. The loop only reads the request, refuses one whose bearer
## has no token's form (`refuseMalformed`, which reads nothing), admits or
## refuses the rest, and writes the answer. Ingest never waits on a read,
## and stays on the loop as the one writer of what hosts ship. The one
## exception to "a worker writes nothing" is GitHub's keys: a benchmark
## read that finds them due fetches and stores them in `oidc_keys`, as an
## ingest would, and that write is idempotent (a `ReplacingMergeTree` keyed
## by `kid`, keeping the newest sighting), so its order against the loop's
## writes does not matter.
##
## BOUNDED, NEVER QUEUED. At most `readWorkers` reads are in flight for the
## whole hub, one per worker, and at most `readsPerReader` for one bearer.
## Within that, each read is in one of three classes (THREE CLASSES,
## below), and two of them have caps of their own. A read over any cap is
## refused at once, `503 refused-busy` with a `Retry-After` of
## `busyRetryAfterSeconds`, rather than held in a queue that a busy reader
## could grow. Since no read is admitted beyond the workers, the job
## channel never holds more than `readWorkers` jobs. `runquota stats
## --fleet` and `runquota bench` retry a `refused-busy` read for a while
## (`fleet_reader.fleetGet`).
##
## THREE CLASSES. A bearer of the right form costs nothing to make up, and
## each made-up one has a digest of its own, so the per-bearer cap alone
## would let a sender of fabricated tokens keep every worker busy and every
## real reader refused. So the loop classes each read before admitting it:
## * KNOWN: a reader token whose digest the loop holds (`known`). It may use
##   every worker. The set is seeded from the reader registry when the pool
##   starts (one job, `seedKnown`, before the hub listens), a reader token
##   answered 200 is added, one answered 401 or 403 removed, and at
##   `maxKnownReaders` the least recently used is evicted. It holds reader
##   tokens only: a GitHub Actions OIDC token is issued per job and used
##   for a few reads, so its digests would only crowd the readers out.
## * OIDC: a benchmark read whose bearer is a compact JWS. Such reads
##   together hold at most `oidcReads` workers, so concurrent CI jobs are
##   answered side by side while forged tokens, which the loop cannot tell
##   from real ones, cannot take a known reader's place.
## * UNVERIFIED: any other bearer of a reader or host token's form. Such
##   reads together hold at most `unverifiedReads` worker.
## The class only chooses which cap applies: a worker still authorizes
## every read against the registry or GitHub's keys, so `readers remove`
## takes effect at the next read.
##
## A READ HAS A DEADLINE, of what it bounds exactly: each statement of a
## read waits for data from ClickHouse at most `readStatementTimeoutMillis`
## at a time (`std/httpclient`'s timeout is per receive), just above the
## 30 s `max_execution_time` the server enforces, and never longer than
## what is left of `readDeadlineMillis`; no statement starts after the
## deadline; a key fetch's `curl --max-time` is the whole seconds left. It
## is not a wall-clock bound on a statement that keeps sending: that one is
## bounded by the server's `max_execution_time`. So a server that stops
## answering costs a worker at most the deadline, and a read ends within
## it unless its last statement is still delivering rows the server has
## been allowed to compute. A worker's requests also carry
## `cancel_http_readonly_queries_on_client_close = 1`, and the read
## statements are sent read-only (`clickhouse.readOnlyParam`), which is
## what makes ClickHouse honour it: a read statement the worker gives up
## on stops on the server too. (The registry lookups are not sent
## read-only; they are short.) The connect has no timeout
## of its own: ClickHouse is on loopback, where the kernel accepts or
## refuses a connection at once unless the listen backlog is full. Past
## the deadline the worker answers `503 failed` and takes the next job.
##
## WHO A READER IS. A reader is identified by the SHA-256 of the bearer it
## presents, computed on the loop. For a reader token that is what the
## reader registry holds for it (`readers`). For an OIDC token it is the
## digest of the whole token, not of its claims, for three reasons: the
## loop must not trust claims it has not verified, and a forged token
## carrying another repository's claims would otherwise use up that
## repository's places; the digest needs no parsing; and a job that asks in
## a loop asks with the one token GitHub issued it, so it is bounded like a
## reader. The cost: two jobs of one repository each hold their own places,
## which the OIDC class's cap still bounds. The name is never used: the hub
## neither logs nor counts readers by name. A bearer that is no one's token
## is counted under its own digest until a worker refuses it, so it cannot
## use up a reader's places.
##
## DATA BETWEEN THREADS. Jobs and answers travel through two
## `system.Channel`s in shared memory. Under ORC (`--threads:on`, Nim 2)
## `send` does not copy: it moves the message's bits into the channel and
## resets the sender's variable (`system/channels_builtin.nim`, `send` and
## `rawSend`), so the receiver owns what the sender owned. That is sound
## only for a message whose memory has one owner: ORC strings and seqs are
## not shared on assignment, but a `ref` (a `JsonNode`, say) would be
## shared with a reference count no thread synchronizes. `ReadJob` and
## `ReadDone` therefore hold only strings, numbers and plain objects of
## them, and `holdsNoRef` refuses to compile otherwise. Each job carries
## its own copy of the connection settings, and each worker makes its own
## HTTP client for every statement (`clickhouse.request`): `std/httpclient`
## is never shared between threads.
##
## SIGNALS. Each worker blocks SIGTERM and SIGINT for itself when it starts
## (`pthread_sigmask`), so those signals reach the event loop's signalfd
## (`hubd.stopOnSignals`) and never a worker, whichever is set up first.
##
## A DEFECT on a worker (an index out of range, say) is not caught: it ends
## the hub with no last checkpoint, as a defect in a handler on the loop
## always did. Only `CatchableError` becomes a `503 failed`.
##
## WAKING THE LOOP. A worker that finishes sends its answer, then triggers one
## `AsyncEvent` registered with the dispatcher (an eventfd on Linux,
## https://nim-lang.org/docs/asyncdispatch.html#newAsyncEvent), which
## `trigger` may be called on from any thread. Its callback, on the loop,
## takes every answer waiting and completes the read's future. Nothing polls:
## the loop sleeps in the dispatcher until a socket or the event is ready.

import std/[asyncdispatch, monotimes, posix, strutils, tables, times]

import runquota_core/sha256
import ./bench_read
import ./benchmarks
import ./clickhouse
import ./read_api
import ./readers

const
  readWorkers* = 4
    ## Reads answered at once for the whole hub: the worker threads
    ## (`hub-tests/support/read_hub` holds the same figure). Small on
    ## purpose: the hub's ClickHouse is on the same machine and also takes
    ## every ingest, and a read is a handful of bounded statements, so a few
    ## at once serve an operator's dashboards and `runquota stats --fleet`
    ## without letting readers crowd out the one writer. Half of
    ## `hubd.maxConnections`: reads in flight hold at most 4 of the 8
    ## connections the hub reads at once. That does not promise an ingest a
    ## connection (slow request heads or refused requests can hold the
    ## others, and every request beyond 8 is refused `503 busy`), but reads
    ## alone can never take them all, and `hubd.maxConnectionsPerPeer`
    ## keeps one address to 2.
  readsPerReader* = 2
    ## Reads one reader may have in flight, so one reader asking in a loop
    ## cannot take every worker from the others.
  oidcReads* = 2
    ## Benchmark reads with an OIDC token in flight, for the whole hub
    ## (THREE CLASSES): two CI jobs comparing at once are both answered,
    ## and two workers are always left to known readers.
  unverifiedReads* = 1
    ## Reads in flight, for the whole hub, of a reader or host token's form
    ## that is not a known reader's (THREE CLASSES).
  maxKnownReaders* = 1024
    ## The reader-token digests the loop remembers; the least recently used
    ## is evicted beyond it.
  readStatementTimeoutMillis* = 35_000
    ## A read's client timeout per statement: ClickHouse's 30 s
    ## `max_execution_time` and 5 s for the answer to arrive.
  readDeadlineMillis* = 60_000
    ## A whole read's, from when its worker takes it.
  busyRetryAfterSeconds* = 1
    ## The `Retry-After` of a `refused-busy` answer. A place frees as soon
    ## as any read in flight answers, which is usually well inside a second.
  refusedBusy* = "refused-busy"

type
  ReadJobKind = enum
    rjRead
      ## Answer a read.
    rjSeed
      ## Read the registry's reader-token digests (`seedKnown`).

  ReadJob = object
    id: int
    kind: ReadJobKind
    ch: ClickHouse
    route, query, authorization: string
    bench: BenchSettings
      ## For a benchmark read: the organisation and where GitHub's keys are.
    nowUnixMillis: int64
      ## For a benchmark read: the hub's clock when the read arrived, read
      ## on the loop (`HubService.now` is the loop's).

  ReadDone = object
    id: int
    outcome: ReadOutcome
    digests: seq[string]
      ## For `rjSeed`: every active reader token's SHA-256.

  ReadClass = enum
    rcKnown, rcOidc, rcUnverified

  WorkerArgs = object
    jobs: ptr Channel[ReadJob]
    done: ptr Channel[ReadDone]
    wake: AsyncEvent

  ReadPool* = ref object
    ## The workers and the loop's view of them. Used from the event loop
    ## only, apart from what the workers reach through `WorkerArgs`.
    ch: ClickHouse
    jobs: ptr Channel[ReadJob]
    done: ptr Channel[ReadDone]
    wake: AsyncEvent
    threads: seq[Thread[WorkerArgs]]
    waiting: Table[int, Future[ReadOutcome]]
      ## Read id to the future its connection awaits.
    nextId: int
    size, perReader: int
    inFlight: int
    perReaderInFlight: CountTable[string]
      ## Token digest to its reads in flight; a digest leaves the table when
      ## its last read is answered.
    known: Table[string, int]
      ## Known reader-token digest to when it was last used, by `useClock`
      ## (THREE CLASSES).
    useClock: int
    classInFlight: array[ReadClass, int]
    seeded*: Future[ReadOutcome]
      ## Completed once the known set is seeded, or seeding failed; the hub
      ## listens only after it.

proc holdsNoRef(T: typedesc): bool {.compileTime.} =
  ## Whether a `T` holds only memory with one owner, so moving it into a
  ## channel hands it over whole (DATA BETWEEN THREADS).
  when T is ref or T is ptr or T is pointer or T is proc or T is cstring:
    false
  elif T is string or T is SomeNumber or T is bool or T is char or
      T is enum:
    true
  elif T is seq or T is array:
    holdsNoRef(typeof(default(T)[0]))
  elif T is object or T is tuple:
    var ok = true
    for _, field in fieldPairs(default(T)):
      if not holdsNoRef(typeof(field)):
        ok = false
    ok
  else:
    false

static:
  doAssert holdsNoRef(ReadJob), "a ReadJob must hold no ref"
  doAssert holdsNoRef(ReadDone), "a ReadDone must hold no ref"

proc blockTerminationSignals() =
  ## SIGNALS in the module header.
  var mask, previous: Sigset
  discard sigemptyset(mask)
  discard sigaddset(mask, SIGTERM)
  discard sigaddset(mask, SIGINT)
  discard pthread_sigmask(SIG_BLOCK, mask, previous)

proc worker(args: WorkerArgs) {.thread.} =
  ## Answers jobs for as long as the process runs. Never raises: whatever a
  ## read raises becomes its `503 failed`, as `handleRead`'s own failures are.
  blockTerminationSignals()
  while true:
    let job = args.jobs[].recv()
    var outcome: ReadOutcome
    # A READ HAS A DEADLINE (module header), counted from here.
    var ch = job.ch
    ch.timeoutMillis = readStatementTimeoutMillis
    ch.cancelOnClientClose = true
    ch.deadline = getMonoTime() + initDuration(milliseconds =
      readDeadlineMillis)
    var digests: seq[string] = @[]
    try:
      # The compiler checks that both handlers are GC-safe (a `{.thread.}`
      # proc may call nothing else): they read no global state but the
      # atomic key-fetch bound (`benchmarks`). Their settings arrive in the
      # job, and every statement makes its own HTTP client.
      outcome =
        if job.kind == rjSeed:
          digests = ch.loadReaders().activeTokenDigests()
          ReadOutcome(status: 200, reason: "ok")
        elif job.route in benchRoutes:
          handleBenchRead(ch, job.route, job.query, job.authorization,
            job.bench, job.nowUnixMillis)
        else:
          handleRead(ch, job.route, job.query, job.authorization)
    except CatchableError as error:
      outcome = ReadOutcome(status: 503, reason: "failed",
        detail: "the fleet store could not answer", failure: error.msg)
    args.done[].send(ReadDone(id: job.id, outcome: outcome,
      digests: digests))
    # After the send: a wake-up always finds the answer it announces.
    args.wake.trigger()

proc remember(pool: ReadPool; digest: string) =
  ## `digest` known, or used again (THREE CLASSES); the least recently used
  ## goes when the set is full.
  inc pool.useClock
  if digest notin pool.known and pool.known.len >= maxKnownReaders:
    var oldest = ""
    var oldestUse = high(int)
    for d, used in pool.known:
      if used < oldestUse:
        oldest = d
        oldestUse = used
    pool.known.del(oldest)
  pool.known[digest] = pool.useClock

proc collect(pool: ReadPool) =
  ## On the loop: completes the future of every answer waiting. `tryRecv`
  ## also returns nothing while a worker holds the channel's lock in its
  ## `send`; that worker triggers the event once it has sent, so its answer
  ## is taken at the next wake-up rather than lost.
  while true:
    let (available, done) = pool.done[].tryRecv()
    if not available:
      break
    for digest in done.digests:
      pool.remember(digest)
    var future: Future[ReadOutcome]
    if pool.waiting.pop(done.id, future):
      future.complete(done.outcome)

proc startReadPool*(ch: ClickHouse; size = readWorkers;
                    perReader = readsPerReader): ReadPool =
  ## Starts `size` workers reading through `ch`, and registers their wake-up
  ## with the current thread's dispatcher. Call it on the event loop that
  ## will `read`.
  doAssert size >= 1 and perReader >= 1
  result = ReadPool(ch: ch, size: size, perReader: perReader,
    waiting: initTable[int, Future[ReadOutcome]](),
    perReaderInFlight: initCountTable[string](),
    known: initTable[string, int]())
  result.jobs = cast[ptr Channel[ReadJob]](allocShared0(
    sizeof(Channel[ReadJob])))
  result.done = cast[ptr Channel[ReadDone]](allocShared0(
    sizeof(Channel[ReadDone])))
  result.jobs[].open()
  result.done[].open()
  result.wake = newAsyncEvent()
  let pool = result
  # The callback runs on this thread's loop, the only one that touches the
  # pool's futures and tables; `false` keeps it registered.
  addEvent(result.wake, proc (fd: AsyncFD): bool {.gcsafe.} =
    {.cast(gcsafe).}:
      pool.collect()
    false)
  # Sized once: a `Thread` must not move after `createThread`.
  result.threads = newSeq[Thread[WorkerArgs]](size)
  for i in 0 ..< size:
    createThread(result.threads[i], worker, WorkerArgs(jobs: result.jobs,
      done: result.done, wake: result.wake))
  # Seed the known set (THREE CLASSES). A failure leaves it empty: readers
  # are then unverified until their next answered read.
  result.seeded = newFuture[ReadOutcome]("read_workers.seedKnown")
  let id = result.nextId
  inc result.nextId
  result.waiting[id] = result.seeded
  result.jobs[].send(ReadJob(id: id, kind: rjSeed, ch: ch))

proc busy(): ReadOutcome =
  ReadOutcome(status: 503, reason: refusedBusy,
    detail: "the hub is answering as many reads as it takes at once; " &
      "retry later", retryAfterSeconds: busyRetryAfterSeconds)

proc refuseMalformed*(route, authorization: string): ReadOutcome =
  ## The refusal of a bearer that is no token's form, made without reading
  ## anything; status 0 when it has one. A benchmark route also takes a
  ## compact JWS, three dot-separated parts, as `bench_read` tells them.
  if route in benchRoutes and bearerOf(authorization).count('.') == 2:
    return ReadOutcome(status: 0)
  refuseBearerForm(authorization)

proc read*(pool: ReadPool; route, query, authorization: string;
           bench: BenchSettings; nowUnixMillis: int64):
    Future[ReadOutcome] {.async.} =
  ## One read request, a stats read or a benchmark read by `route`,
  ## answered on a worker. A bearer of no token's form is refused here,
  ## reading nothing; a read over the hub's, its bearer's or its class's cap
  ## is refused at once (`refused-busy`). Admission runs before the first
  ## `await`, so on the one loop it is never interleaved with another's.
  let malformed = refuseMalformed(route, authorization)
  if malformed.status != 0:
    return malformed
  let bearer = bearerOf(authorization)
  let reader = sha256Hex(bearer)
  let class =
    if reader in pool.known: rcKnown
    elif route in benchRoutes and bearer.count('.') == 2: rcOidc
    else: rcUnverified
  let classFull =
    case class
    of rcKnown: false
    of rcOidc: pool.classInFlight[rcOidc] >= oidcReads
    of rcUnverified: pool.classInFlight[rcUnverified] >= unverifiedReads
  if pool.inFlight >= pool.size or
      pool.perReaderInFlight.getOrDefault(reader) >= pool.perReader or
      classFull:
    return busy()
  inc pool.inFlight
  pool.perReaderInFlight.inc(reader)
  inc pool.classInFlight[class]
  if class == rcKnown:
    pool.remember(reader)
  try:
    let id = pool.nextId
    inc pool.nextId
    let answer = newFuture[ReadOutcome]("read_workers.read")
    pool.waiting[id] = answer
    pool.jobs[].send(ReadJob(id: id, ch: pool.ch, route: route, query: query,
      authorization: authorization, bench: bench,
      nowUnixMillis: nowUnixMillis))
    result = await answer
    # Reader tokens only: an OIDC token never becomes known.
    if result.status == 200 and isReaderTokenForm(bearer):
      pool.remember(reader)
    elif result.status in [401, 403]:
      pool.known.del(reader)
  finally:
    dec pool.classInFlight[class]
    dec pool.inFlight
    pool.perReaderInFlight.inc(reader, -1)
    if pool.perReaderInFlight.getOrDefault(reader) <= 0:
      pool.perReaderInFlight.del(reader)
