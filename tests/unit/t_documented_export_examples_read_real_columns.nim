## Every `runquota stats export | jq …` example in the documentation reads
## only fields an exported row actually carries.
##
## Property protected: a documented recipe for reading the history works when
## pasted. It once did not: the `stats export` section of the usage guide
## grouped rows by `.stats_key`, a field no row has (the stats key is exported
## as `command_stats_id`). jq reads a missing field as `null` without an
## error, so the example "worked" and put every row in a single group: wrong
## answers, exit 0.
##
## NO MOCKS. The subject is the shipped `exportColumns()` (the exact column
## list the daemon renders each export row from) and the real documentation
## files read from disk.

import std/[os, sets, strutils, unittest]

import runquota_observation_store/query

const
  RepoRoot = currentSourcePath().parentDir().parentDir().parentDir()

proc documentationFiles(): seq[string] =
  ## README.md plus every Markdown file under docs/, so a recipe added in any
  ## guide, including the agents' one, is covered without a list to update.
  result.add RepoRoot / "README.md"
  for path in walkDirRec(RepoRoot / "docs"):
    if path.endsWith(".md"):
      result.add path

proc exportCommands(path: string): seq[string] =
  ## Each fenced `runquota stats export … | jq …` command, with continuation
  ## lines joined: a command runs on while a line ends in `\` or a single
  ## quote opened on an earlier line is still open.
  var inFence = false
  var current = ""
  var open = false
  for raw in readFile(path).splitLines():
    let line = raw.strip()
    if line.startsWith("```"):
      inFence = not inFence
      if "jq" in current: result.add current
      current = ""
      open = false
      continue
    if not inFence: continue
    if current.len == 0:
      if not line.startsWith("runquota stats export"):
        continue
      current = line
    else:
      current.add " " & line
    open = open xor (line.count('\'') mod 2 == 1)
    if not open and not line.endsWith("\\"):
      # Only a command that pipes into jq has field reads to check; the pipe
      # may sit on a continuation line, so this is decided on the whole.
      if "jq" in current: result.add current
      current = ""

proc fieldReads(command: string): seq[string] =
  ## The `.name` field reads inside the command's single-quoted jq programs.
  ## `.[…]`, `.95` and the like are not field reads and are skipped.
  var quoted = false
  var i = 0
  while i < command.len:
    let c = command[i]
    if c == '\'':
      quoted = not quoted
    elif quoted and c == '.' and i + 1 < command.len and
        command[i + 1] in {'a'..'z', 'A'..'Z', '_'} and
        (i == 0 or command[i - 1] notin {'a'..'z', 'A'..'Z', '0'..'9', '_'}):
      var j = i + 1
      while j < command.len and command[j] in {'a'..'z', 'A'..'Z', '0'..'9', '_'}:
        inc j
      result.add command[i + 1 ..< j]
      i = j
      continue
    inc i

suite "documented export recipes read real columns":
  var columns = initHashSet[string]()
  for column in exportColumns():
    columns.incl column.name

  test "the column list is the real one":
    # Anti-vacuity: a renamed or emptied list would make every check pass.
    check "command_stats_id" in columns
    check "duration_millis" in columns
    check columns.len > 20

  test "the scan finds the documented recipes":
    # Anti-vacuity: a parser that found no command would check nothing.
    var commands = 0
    for path in documentationFiles():
      commands += exportCommands(path).len
    check commands >= 1

  test "every field a recipe reads is an export column":
    for path in documentationFiles():
      for command in exportCommands(path):
        for field in fieldReads(command):
          check field in columns
          if field notin columns:
            checkpoint(path.relativePath(RepoRoot) & ": `." & field &
              "` is not an export column, in `" & command & "`")
