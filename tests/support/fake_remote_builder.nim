## A FAKE `nix __build-remote`, shared by the hook's tests: a test binary
## that imports this module and calls `runFakeRemoteBuilderIfAsked()` at
## start becomes the fake when the hook runs it as its remote-builder child
## (as the worker's executable, or as `$NIX_BIN_DIR/nix`, a link to it).
## Why a fake, and where the real program is used instead, is said in each
## test file's header.
##
## Besides the per-child plans of `FakeActionsVar`, `FakeAllVar` names one
## action every child uses for every `try` (the end-to-end starvation case:
## many children, each accepting in turn).

import std/[json, os, posix, streams, strutils]

import runquota_cli_support/nix_hook

# -------------------------------------------------------------------------
# The fake remote builder: this binary, run by the hook as
# `<program> __build-remote <verbosity>` (see the header for why it is a
# fake). It speaks the build-hook protocol as `nix __build-remote` does
# (`src/nix/build-remote/build-remote.cc`): the settings preamble, then
# `try` requests answered on standard error, and after `# accept` the
# machine line, the inputs and wanted outputs, and its exit status. It
# records what it received in `FakeLogVar`'s file and answers as
# `FakeActionsVar` says: `;`-separated lists, the k-th for the k-th child
# started, each a `,`-separated list of answers to its successive tries.
# -------------------------------------------------------------------------

const
  FakeLogVar* = "RQTEST_FAKE_REMOTE_LOG"
  FakeActionsVar* = "RQTEST_FAKE_REMOTE_ACTIONS"
  FakeAllVar* = "RQTEST_FAKE_REMOTE_ALL"
    ## One action for every child and every try (overrides the plans).
  FakeSlotVar* = "RQTEST_FAKE_REMOTE_SLOT"
    ## The slot lock file of `slot-accept` (one remote build at a time).
  FakeMachine* = "rq-fake-machine://builder"

proc flockSlot(fd: cint; operation: cint): cint {.
  importc: "flock", header: "<sys/file.h>".}

proc fakeRecord(line: string) =
  let log = open(getEnv(FakeLogVar), fmAppend)
  log.write(line & "\n")
  log.close()

proc fakeSay(line: string) =
  stderr.write(line & "\n")
  stderr.flushFile()

proc fakeReadRaw(input: Stream; raw: var string): string =
  ## One wire string, also appended raw (length, bytes, padding) to `raw`.
  let length = input.readWireU64()
  raw.add(wireU64(length))
  result = input.readStr(int(length))
  raw.add(result)
  let padding = (8 - int(length mod 8)) mod 8
  raw.add(input.readStr(padding))

proc fakeOpenFds(): seq[int] =
  ## The descriptors this process was started with, by `fcntl(F_GETFD)`
  ## (portable; read before this process opens anything).
  for fd in 0 ..< 256:
    if fcntl(cint(fd), F_GETFD) >= 0: result.add(fd)

proc fakeRemoteBuilder(): int =
  let fds = fakeOpenFds()
  var index = 0
  if fileExists(getEnv(FakeLogVar)):
    for line in lines(getEnv(FakeLogVar)):
      if line.startsWith("start "): inc index
  fakeRecord("start " & $index & " argv0=" & paramStr(0) & " verbosity=" &
    (if paramCount() >= 2: paramStr(2) else: "") & " ppid=" &
    $getppid() & " pgrp=" & $getpgrp() & " fds=" & fds.join(","))
  let input = newFileStream(stdin)
  # The preamble, kept raw, as `build-remote` reads it.
  var raw = ""
  while true:
    let flag = input.readWireU64()
    raw.add(wireU64(flag))
    if flag == 0: break
    discard fakeReadRaw(input, raw)
    discard fakeReadRaw(input, raw)
  writeFile(getEnv(FakeLogVar) & ".preamble." & $index, raw)
  let plans = getEnv(FakeActionsVar).split(';')
  let actions =
    if getEnv(FakeAllVar).len > 0: @[getEnv(FakeAllVar)]
    else: (if index < plans.len: plans[index] else: "decline").split(',')
  var tries = 0
  while true:
    var word = ""
    try:
      word = input.readStr(int(input.readWireU64()))
      discard input.readStr((8 - word.len mod 8) mod 8)
    except IOError, EOFError:
      fakeRecord("eof")
      if "bye" in actions:
        # Says something after its input ended, as the worker's build
        # operation ends: the hook must still pass it on.
        fakeSay("@nix " & $(%*{"action": "msg", "level": 1,
          "msg": "rq-fake-remote: bye"}))
        sleep(300)
      return 0
    if word != "try":
      fakeRecord("eof")
      return 0
    var ignored = ""
    let willing = input.readWireU64()
    let platform = fakeReadRaw(input, ignored)
    let drv = fakeReadRaw(input, ignored)
    var features: seq[string] = @[]
    for _ in 0'u64 ..< input.readWireU64():
      features.add(fakeReadRaw(input, ignored))
    fakeRecord("try " & $willing & " " & platform & " " & drv & " " &
      features.join(","))
    var action = if tries < actions.len: actions[tries] else: actions[^1]
    var holdMillis = parseInt(getEnv("RQTEST_FAKE_HOLD_MILLIS", "3000"))
    if ':' in action:
      holdMillis = parseInt(action.split(':')[1])
      action = action.split(':')[0]
    inc tries
    case action
    of "decline", "postpone", "decline-permanently":
      fakeSay("@nix " & $(%*{"action": "msg", "level": 1,
        "msg": "rq-fake-remote: " & action & " " & drv}))
      fakeSay("# " & action)
    of "plain-decline":
      # A line that is not a structured message: passed on as it is.
      fakeSay("rq-fake-remote plain line for " & drv)
      fakeSay("# decline")
    of "decline-exit":
      fakeSay("# decline")
      fakeRecord("exiting idle")
      return 0
    of "die":
      fakeRecord("dying before the reply")
      return 7
    of "slow-postpone":
      # A remote builder that takes long to answer (an ssh connection
      # timing out), past a granted holder's unclaimed time.
      sleep(parseInt(getEnv("RQTEST_FAKE_SLOW_MILLIS", "5000")))
      fakeSay("# postpone")
    of "bye":
      fakeSay("# postpone")
    of "chatty-slow-postpone":
      # Slow, like "slow-postpone", but logging every 500 ms meanwhile
      # (`build-remote` logs while it connects): the hook's keep-alive
      # for granted holders must not depend on a silent child.
      let total = parseInt(getEnv("RQTEST_FAKE_SLOW_MILLIS", "5000"))
      var waited = 0
      while waited < total:
        fakeSay("@nix " & $(%*{"action": "msg", "level": 4,
          "msg": "rq-fake-remote: still connecting"}))
        sleep(500)
        waited += 500
      fakeSay("# postpone")
    of "accept-burst":
      # The machine line and log lines in ONE write: the hook reads them
      # together, and must pass on what follows the machine line.
      stderr.write("# accept\n" & FakeMachine & "\n" &
        "@nix " & $(%*{"action": "msg", "level": 1,
          "msg": "rq-fake-remote: burst one"}) & "\n" &
        "@nix " & $(%*{"action": "msg", "level": 1,
          "msg": "rq-fake-remote: burst two"}) & "\n")
      stderr.flushFile()
      for _ in 0'u64 ..< input.readWireU64():
        discard fakeReadRaw(input, ignored)
      for _ in 0'u64 ..< input.readWireU64():
        discard fakeReadRaw(input, ignored)
      var rest = ""
      try: rest = input.readAll()
      except IOError: discard
      return 0
    of "slot-accept":
      # As `build-remote` with one machine of one slot: accept only when
      # the slot lock can be taken (held until this child exits),
      # otherwise postpone; then "build" for `RQTEST_FAKE_HOLD_MILLIS`
      # and fail, as a remote build that cannot produce the outputs
      # here. Many children in turn make a steady stream of accepts.
      let slot = posix.open(getEnv(FakeSlotVar).cstring,
        O_RDWR or O_CREAT, 0o600)
      if slot < 0 or flockSlot(slot, 2 or 4) != 0:   # LOCK_EX | LOCK_NB
        if slot >= 0: discard posix.close(slot)
        fakeSay("# postpone")
      else:
        fakeSay("# accept")
        fakeSay(FakeMachine)
        for _ in 0'u64 ..< input.readWireU64():
          discard fakeReadRaw(input, ignored)
        for _ in 0'u64 ..< input.readWireU64():
          discard fakeReadRaw(input, ignored)
        fakeRecord("holding " & drv)
        sleep(parseInt(getEnv("RQTEST_FAKE_HOLD_MILLIS", "3000")))
        fakeSay("@nix " & $(%*{"action": "msg", "level": 0,
          "msg": "rq-fake-remote: failed " & drv}))
        return 1
    of "accept-hold", "accept-chatty-hold":
      # Accepts and holds the remote build `RQTEST_FAKE_HOLD_MILLIS` (or
      # the milliseconds after `:`, per child), then fails it. The chatty
      # one first writes about 1 MiB of log lines, more than a pipe holds,
      # as a remote build's log can.
      fakeSay("# accept")
      fakeSay(FakeMachine)
      for _ in 0'u64 ..< input.readWireU64():
        discard fakeReadRaw(input, ignored)
      for _ in 0'u64 ..< input.readWireU64():
        discard fakeReadRaw(input, ignored)
      fakeRecord("holding " & drv)
      if action == "accept-chatty-hold":
        let line = "@nix " & $(%*{"action": "msg", "level": 4,
          "msg": "rq-fake-remote: chatter " & repeat('c', 1000)})
        for _ in 0 ..< 1000: fakeSay(line)
        fakeRecord("chattered")
      sleep(holdMillis)
      return 1
    of "longline":
      # One line longer than the hook's bound, with no reply after it.
      stderr.write(repeat('x', RemoteLineLimit + 16))
      stderr.flushFile()
      sleep(30_000)
      return 0
    of "accept-killed":
      # Accepts, names the machine, then dies by a signal mid-build.
      fakeSay("# accept")
      fakeSay(FakeMachine)
      fakeRecord("killing itself")
      discard kill(getpid(), SIGKILL)
      sleep(30_000)
      return 0
    of "accept-linger":
      # Accepts and finishes the conversation, then closes its output
      # but does not exit: the hook must not wait for it forever.
      fakeSay("# accept")
      fakeSay(FakeMachine)
      for _ in 0'u64 ..< input.readWireU64():
        discard fakeReadRaw(input, ignored)
      for _ in 0'u64 ..< input.readWireU64():
        discard fakeReadRaw(input, ignored)
      fakeRecord("lingering")
      for fd in [1, 2, 4, 5]: discard posix.close(cint(fd))
      sleep(30_000)
      fakeRecord("lingered to the end")
      return 0
    of "bad":
      fakeSay("# maybe")
      # A misbehaving builder that would then hang: the hook must not
      # wait for it.
      sleep(30_000)
      return 0
    of "accept", "accept-fail":
      fakeSay("@nix " & $(%*{"action": "msg", "level": 1,
        "msg": "rq-fake-remote: connecting for " & drv}))
      fakeSay("# accept")
      fakeSay(FakeMachine)
      var inputs, outputs: seq[string] = @[]
      for _ in 0'u64 ..< input.readWireU64():
        inputs.add(fakeReadRaw(input, ignored))
      for _ in 0'u64 ..< input.readWireU64():
        outputs.add(fakeReadRaw(input, ignored))
      fakeRecord("accepted inputs=" & inputs.join(",") & " outputs=" &
        outputs.join(","))
      # The remote's build log goes to descriptor 4, as `log-fd=4` makes
      # the remote store's ssh write it (`machines.cc`).
      discard posix.write(cint(4), cstring("rq-fake-builder-output " & drv &
        "\n"), ("rq-fake-builder-output " & drv & "\n").len)
      fakeSay("@nix " & $(%*{"action": "msg", "level": 0,
        "msg": "rq-fake-remote: built " & drv}))
      # The worker closes its end after the wanted outputs.
      var rest = ""
      try: rest = input.readAll()
      except IOError: discard
      fakeRecord("stdin closed after " & $rest.len & " more bytes")
      return (if action == "accept": 0 else: 3)
    else:
      fakeSay("# decline")

proc runFakeRemoteBuilderIfAsked*() =
  ## Runs the fake and exits when this binary was started as the hook's
  ## remote-builder child (`<program> __build-remote <verbosity>`).
  if paramCount() >= 1 and paramStr(1) == "__build-remote":
    quit(fakeRemoteBuilder())
