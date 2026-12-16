## Two `runquota config set` edits that overlap are applied one after the
## other, and neither is lost.
##
## THE DEFECT THIS GUARDS. `set` and `unset` read the host file, edit it in
## memory and rename a temporary over it. Without a lock, two overlapping
## edits each start from the same file, and the later rename drops the
## earlier edit while both commands print `wrote <file>` and exit 0. On a
## host that two administrators configure, a budget change is lost without a
## trace. The verbs now hold an exclusive lock on `<file>.lock`, beside the
## host file, from before the read until after the rename, so overlapping
## edits are applied one after the other, each to the file the other wrote.
##
## HOW THE OVERLAP IS FORCED, rather than hoped for. The first edit runs with
## `RUNQUOTA_TEST_CONFIG_EDIT_PAUSE`, the verb's test-only pause point between
## its read and its rename: it says it got there by creating `<gate>.reached`
## and waits until `<gate>` exists. The second edit starts while the first
## waits there. With the lock it cannot even read the file, so it is still
## running when the first is released; without the lock it reads the file
## the first has not yet replaced, finishes, and the first's rename then
## drops its edit.
##
## WHAT IS ASSERTED: both exit 0; the second was still running while the
## first was paused (it did not read the file until the first had renamed);
## the file holds both keys. Negative control: the same two edits one after
## the other give the same file, so the fixture and the comparison are
## sound. The falsifying mutation is the lock removed: the paused run leaves
## only one of the two keys.
##
## NO MOCKS: the shipped `runquota` binary on a private host file (`--file`,
## `--no-reload`, so no daemon is involved and the host's real file is never
## read or written).

import std/[os, osproc, streams, strtabs, strutils, times, unittest]

import daemon_binary

const
  CpuKey = "machine.cpu_milli"
  CpuValue = "16000"
  PoolKey = "pools.compile"
  PoolValue = "8"
  StartBudgetMillis = 30_000
  BlockedWindowMillis = 1_500
    ## How long the second edit must stay unfinished while the first is
    ## paused. Without the lock it reads, edits and renames a small file in
    ## a few milliseconds, so this window separates the two by orders of
    ## magnitude even on a loaded host.

proc scratchRoot(name: string): string =
  result = getTempDir() / ("rq-cfglock-" & $getCurrentProcessId() & "-" & name)
  removeDir(result)
  createDir(result)

proc startSet(file, key, value: string; gate = ""): Process =
  var env = newStringTable(modeCaseSensitive)
  for name, val in envPairs():
    env[name] = val
  env.del("RUNQUOTA_TEST_CONFIG_EDIT_PAUSE")
  if gate.len > 0:
    env["RUNQUOTA_TEST_CONFIG_EDIT_PAUSE"] = gate
  startProcess(cliPath(), env = env,
    args = ["config", "set", "--file", file, "--no-reload", key, value],
    options = {poStdErrToStdOut})

proc finish(p: Process): (int, string) =
  let text = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  (code, text)

proc setLine(text, name, value: string): bool =
  ## Whether `text` has an UNCOMMENTED `name = value` line. The template the
  ## verb starts from carries every key commented out (`# compile = 8`), so a
  ## substring match would find a key that was never written.
  for raw in text.splitLines():
    let line = raw.strip()
    if line.startsWith(name & " ") or line.startsWith(name & "="):
      if line.split('=', 1)[1].strip().split('#', 1)[0].strip() == value:
        return true
  false

proc holdsBoth(text: string): bool =
  setLine(text, "cpu_milli", CpuValue) and setLine(text, "compile", PoolValue)

suite "overlapping config set edits":

  test "two overlapping edits both reach the file":
    let root = scratchRoot("overlap")
    defer: removeDir(root)
    let file = root / "runquotad.toml"
    let gate = root / "gate"
    require fileExists(cliPath())

    var first = startSet(file, CpuKey, CpuValue, gate)
    # The first edit has read the file and is paused before its rename.
    let deadline = epochTime() + StartBudgetMillis / 1000
    while not fileExists(gate & ".reached") and epochTime() < deadline and
        first.running:
      sleep(20)
    require fileExists(gate & ".reached")

    var second = startSet(file, PoolKey, PoolValue)
    sleep(BlockedWindowMillis)
    # With the lock the second edit is waiting for it, before its read.
    let secondWaited = second.running
    writeFile(gate, "")
    let (firstCode, firstText) = first.finish()
    let (secondCode, secondText) = second.finish()
    let content = readFile(file)
    checkpoint "first: " & firstText
    checkpoint "second: " & secondText
    checkpoint "file:\n" & content
    check firstCode == 0
    check secondCode == 0
    check secondWaited
    check holdsBoth(content)
    # The lock file stays, created on first use and never removed.
    check fileExists(file & ".lock")

  test "negative control: the same edits one after the other give both keys":
    let root = scratchRoot("serial")
    defer: removeDir(root)
    let file = root / "runquotad.toml"
    let (a, aText) = startSet(file, CpuKey, CpuValue).finish()
    let (b, bText) = startSet(file, PoolKey, PoolValue).finish()
    checkpoint aText & bText
    check a == 0
    check b == 0
    check holdsBoth(readFile(file))
