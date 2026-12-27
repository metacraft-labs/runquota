## `runquota run --help` names every flag `run` accepts.
##
## Property protected: a flag `parseRunArgs` takes is never missing from
## `run`'s help, neither from its synopsis nor from its flag list, nor from
## the `run` table of the CLI guide. The flags are read from the parser's own
## `of "--flag"` branches, so a flag added to the parser and not to the help
## fails here.
##
## NO MOCKS. The subjects are the shipped parser source, the shipped
## `renderVerbHelp` text and the guide read from disk.

import std/[os, strutils, unittest]

import runquota_cli_support/verb_help

const
  RepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  ParserSource = RepoRoot / "libs" / "runquota_cli_support" / "src" /
    "runquota_cli_support" / "run_command.nim"
  Guide = RepoRoot / "docs" / "book-isonim" / "content" / "usage_guide" /
    "cli.md"

proc parsedFlags(): seq[string] =
  ## The `--flag` labels of `parseRunArgs`'s `of` branches, `--` excluded.
  var inParser = false
  for raw in readFile(ParserSource).splitLines():
    if raw.startsWith("proc parseRunArgs"):
      inParser = true
      continue
    if inParser and raw.startsWith("proc "): break
    let line = raw.strip()
    if inParser and line.startsWith("of \""):
      for part in line[3 .. ^1].split(','):
        let flag = part.strip().strip(chars = {':', ' '}).strip(chars = {'"'})
        if flag.startsWith("--") and flag.len > 2: result.add flag

proc guideRunRows(): seq[string] =
  ## The flag column of the guide's `run` table: the table whose rows start
  ## with `--width`.
  var taking = false
  for line in readFile(Guide).splitLines():
    if line.startsWith("| `--width"): taking = true
    if taking:
      if not line.startsWith("|"): break
      result.add line.split('|')[1]

suite "run help names every flag run accepts":
  let flags = parsedFlags()
  let help = renderVerbHelp("runquota", "run")
  let synopsis = help.splitLines()[0 .. 1].join("\n")
  let flagList = help[max(0, help.find("  flags:")) .. ^1]

  test "the parser's flags were found":
    # Anti-vacuity: the source scan saw the flags known to exist.
    for known in ["--width", "--mem", "--expect-mem", "--label", "--verbose"]:
      check known in flags
    check flags.len >= 12

  test "each flag is in run's synopsis, its flag list and the guide":
    let rows = guideRunRows()
    check rows.len > 0
    for flag in flags:
      check ("[" & flag & " ") in synopsis or ("[" & flag & "]") in synopsis or
        ("[" & flag & "|") in synopsis
      check ("    " & flag & " ") in flagList or ("    " & flag & ",") in flagList
      var inGuide = false
      for row in rows:
        if ("`" & flag) in row: inGuide = true
      check inGuide
      if not inGuide: checkpoint(flag & " is not in the guide's run table")

  test "--mem and --expect-mem are told apart":
    check "the run is admitted at the larger one" in flagList
    check "admitted at the larger of the two" in readFile(Guide)
