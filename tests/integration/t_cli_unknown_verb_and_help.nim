## `runquota` refuses a verb it does not have, and answers `--help` for every
## verb it does.
##
## Properties protected:
##
## - An unknown top-level verb is a usage error: exit 2, the refusal and the
##   general usage on stderr, nothing on stdout (under `--json`, stdout is
##   one JSON error object). `--help` after an unknown verb does not turn it
##   into a success. A misspelt verb that exited 0 with the usage on stdout
##   was indistinguishable, to a script, from a verb that ran.
## - A bare `runquota` is a usage error (exit 2, usage on stderr), and
##   `runquota --help` / `-h` is a success (exit 0, usage on stdout).
## - `runquota <verb> --help` and `runquota <verb> <sub-verb> --help` exit 0
##   with that verb's own help on stdout and nothing on stderr, for EVERY
##   verb and sub-verb, with no daemon to contact and nothing changed. The
##   verbs are enumerated from the dispatcher's own table, so a verb added
##   without help fails here. That exit status is the supported probe for
##   whether a verb exists in a build.
## - An unknown sub-verb of a verb that has sub-verbs is refused with exit 2.
## - Every verb's help gives each flag of its synopsis a line of its own,
##   and every verb that prints a table or JSON names its output fields.
## - Every entry of the table is wired in the dispatcher.
##
## NO MOCKS. Every answer asserted on comes from running the shipped
## `build/bin/runquota` as a process and reading its stdout, its stderr and
## its exit status, kept apart. No daemon is started: `RUNQUOTA_SOCKET`
## names a socket that does not exist, so a `--help` that contacted a daemon
## would fail (or print a refusal) instead of passing. The in-process
## reads are the dispatcher's exported verb table and the general usage
## rendered from it: they are the lists under test (which verbs exist, which
## flags each synopsis shows), not a stand-in for the binary's behaviour.
## The output-field case also reads the real sources under libs/ and apps/,
## to check that every field a help names is one the code emits.

import std/[json, os, strutils, unittest]

import runquota_core
import runquota_core/image_digest
import daemon_binary
import pinned_cpu_pressure
import runquota_cli_support
from runquota_core/child_process import runCapturedProcess

type CliResult = object
  outText: string
  errText: string
  code: int

proc runCli(args: varargs[string]): CliResult =
  ## The shipped binary, with stdout and stderr kept apart: which stream a
  ## line lands on is part of the contract under test.
  var argv: seq[string] = @[]
  for arg in args:
    argv.add(arg)
  let captured = runCapturedProcess(cliPath(), argv, options = {})
  doAssert captured.failure.len == 0, captured.failure
  CliResult(outText: captured.output, errText: captured.error,
    code: captured.exitCode)

proc describe(answer: CliResult): string =
  "exit " & $answer.code & "\n--- stdout:\n" & answer.outText &
    "\n--- stderr:\n" & answer.errText

proc helpTargets(): seq[seq[string]] =
  ## Every `[verb]` and `[verb, sub-verb]` the dispatcher's table declares.
  for entry in VerbHelpTable:
    if @[entry.verb] notin result:
      result.add(@[entry.verb])
    if entry.subVerb.len > 0:
      result.add(@[entry.verb, entry.subVerb])

proc verbsWithSubVerbs(): seq[string] =
  for entry in VerbHelpTable:
    if entry.subVerb.len > 0 and entry.verb notin result:
      result.add(entry.verb)

proc usageCommandWords(usage: string): seq[seq[string]] =
  ## `[verb]` or `[verb, sub-verb]` of every `  runquota <verb>` line of the
  ## general usage. A second word is a sub-verb when it is a lower-case
  ## word; `KEY`, `SESSION_ID`, `[--json]` and the like are arguments.
  for line in usage.splitLines():
    if not line.startsWith("  runquota "):
      continue
    let words = line.strip().splitWhitespace()
    if words.len < 2 or words[1].startsWith("-"):
      continue
    var target = @[words[1]]
    if words.len >= 3 and words[2].len > 0 and
        words[2].allCharsInSet({'a' .. 'z', '-'}) and
        not words[2].startsWith("-"):
      target.add(words[2])
    if target notin result:
      result.add(target)

const
  RepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
  TableOrJsonVerbs = ["explain", "stats-table", "config show",
    "observations export", "bench compare", "pressure report",
    "sessions", "leases", "topology", "estimates", "observations"]
    ## Verbs that print a table or JSON without a `--json` flag in their
    ## synopsis (the inspection verbs require it, so it is in theirs).

proc synopsisFlags(synopsis: string): seq[string] =
  ## Every `--flag` a synopsis shows, with the brackets, bars, slashes and
  ## `=VALUE` around it taken off FIRST: `[--json]`, `(--pid`,
  ## `SIZE|--reset]` and `--project/--entry-point` all name flags.
  for word in synopsis.splitWhitespace():
    for part in word.split({'|', '/'}):
      var flag = part.strip(chars = {'[', ']', '(', ')', ',', ';', '.', ':'})
      let eq = flag.find('=')
      if eq >= 0: flag = flag[0 ..< eq]
      if flag.len > 2 and flag.startsWith("--") and flag notin result:
        result.add(flag)

proc outputSection(details: string): string =
  ## The `  output` section of a verb's details, up to the next section.
  var taking = false
  for line in details.splitLines():
    if line.startsWith("  ") and not line.startsWith("   "):
      taking = line.startsWith("  output")
    if taking: result.add(line & "\n")

proc snakeCaseWords(text: string): seq[string] =
  ## `name_like_this` words: the field names a help text quotes.
  var word = ""
  for c in text & " ":
    if c in {'a' .. 'z', '0' .. '9', '_'}:
      word.add(c)
    else:
      if '_' in word and word[0] in {'a' .. 'z'} and
          not word.endsWith("_") and word notin result:
        result.add(word)
      word = ""

suite "runquota refuses unknown verbs and answers --help":
  let root = getTempDir() / ("rq-help-" & $getCurrentProcessId())
  removeDir(root)
  createDir(root)
  let endpointDir = root / "ep"
  createDir(endpointDir)
  # NO DAEMON: an absent socket, and an empty per-user endpoint directory
  # that is checked at the end for anything a `--help` wrote.
  putEnv("RUNQUOTA_SOCKET", root / "absent.sock")
  putEnv("RUNQUOTA_USER_ENDPOINT_DIR", endpointDir)

  test "an unknown verb exits 2 with the refusal on stderr":
    for args in [@["no-such-verb"], @["no-such-verb", "--help"]]:
      let answer = runCli(args)
      checkpoint(args.join(" ") & ": " & describe(answer))
      check answer.code == 2
      check answer.outText.len == 0
      check "runquota: unrecognised verb 'no-such-verb'" in answer.errText
      check "usage:" in answer.errText

  test "an unknown verb under --json puts the error on stdout as JSON":
    let answer = runCli("no-such-verb", "--json")
    checkpoint(describe(answer))
    check answer.code == 2
    var parsed: JsonNode
    try:
      parsed = parseJson(answer.outText)
    except CatchableError:
      parsed = newJNull()
    check parsed.kind == JObject
    check parsed{"error"}.getStr() == "unrecognised verb 'no-such-verb'"
    check "runquota: unrecognised verb 'no-such-verb'" in answer.errText
    check "usage:" in answer.errText

  test "a bare runquota is a usage error":
    let answer = runCli()
    checkpoint(describe(answer))
    check answer.code == 2
    check answer.outText.len == 0
    check "usage:" in answer.errText

  test "--help and -h print the general usage on stdout and exit 0":
    for flag in ["--help", "-h"]:
      let answer = runCli(flag)
      checkpoint(flag & ": " & describe(answer))
      check answer.code == 0
      check "usage:" in answer.outText
      check "  runquota stats summary" in answer.outText
      check answer.errText.len == 0

  test "the general usage and the verb table list the same commands":
    # Drift in either direction fails: a usage line with no table entry
    # would have no per-verb help, and a table entry missing from the usage
    # would be a verb nobody is told about.
    let fromUsage = usageCommandWords(renderUsage("runquota"))
    var fromTable: seq[seq[string]] = @[]
    for entry in VerbHelpTable:
      fromTable.add(if entry.subVerb.len > 0: @[entry.verb, entry.subVerb]
        else: @[entry.verb])
    for target in fromUsage:
      checkpoint("usage line without a table entry: " & target.join(" "))
      check target in fromTable
    for target in fromTable:
      checkpoint("table entry without a usage line: " & target.join(" "))
      check target in fromUsage

  test "every flag a synopsis shows has its own line in that verb's help":
    # The per-verb help states each flag with a one-line meaning. A flag
    # added to a synopsis without that line fails here, by name. Only the
    # DETAILS count as describing a flag: the synopsis itself (`--cap
    # holds the tree ...`) names flags in prose, which is not a flag line.
    var checked = 0
    for entry in VerbHelpTable:
      var described: seq[string] = @[]
      for line in entry.details.splitLines():
        let text = line.strip()
        if text.startsWith("--"):
          described.add(text.splitWhitespace()[0].strip(chars = {','}))
      for flag in synopsisFlags(entry.synopsis):
        inc checked
        if flag notin described:
          checkpoint(entry.verb & " " & entry.subVerb & ": " & flag &
            " has no line in its help")
          check false
    # Every bracketed, piped and parenthesised flag is reached: a parser
    # that skipped them (as one once did, checking for `--` before
    # stripping `[`) would see a small fraction of these.
    check checked >= 100

  test "every verb that prints a table or JSON names its output fields":
    # The help of each verb that prints JSON (`--json` in its synopsis) or
    # a table has an `output` section, and every snake_case field it names
    # is a field the source really emits: a quoted name in the code under
    # libs/ or apps/. A field renamed in the producer and not in the help
    # fails here by name.
    var source = ""
    for dir in [RepoRoot / "libs", RepoRoot / "apps"]:
      for path in walkDirRec(dir):
        if path.endsWith(".nim"):
          source.add(readFile(path))
    for entry in VerbHelpTable:
      let target = (entry.verb & " " & entry.subVerb).strip()
      let printsOutput = "--json" in entry.synopsis or
        target in TableOrJsonVerbs
      let section = outputSection(entry.details)
      if printsOutput:
        checkpoint(target & ": no output section in its help")
        check section.len > 0
      for field in snakeCaseWords(section):
        if ("\"" & field) notin source:
          checkpoint(target & ": its help names a field '" & field &
            "' that no source emits")
          check false

  test "every verb and sub-verb answers --help on stdout, exit 0":
    let targets = helpTargets()
    check targets.len >= 30
    for target in targets:
      let answer = runCli(target & @["--help"])
      checkpoint(target.join(" ") & " --help: " & describe(answer))
      check answer.code == 0
      check answer.errText.len == 0
      check ("runquota " & target.join(" ")) in answer.outText
      # Help is not the general usage: it names this verb, not the others.
      check answer.outText.len < renderUsage("runquota").len or
        target.len == 1

  test "--help anywhere after the verb asks for help and ignores the rest":
    for args in [@["stats", "top", "KEY", "--limit", "5", "--help"],
                 @["status", "--json", "--help"],
                 @["run", "--width", "2", "--help", "--", "true"],
                 @["config", "set", "machine.cpu_milli", "1000", "--file",
                   root / "budget.toml", "--help"],
                 @["daemon", "pin", root / "pinned-runquotad", "--help"],
                 @["daemon", "start", "--help"]]:
      let answer = runCli(args)
      checkpoint(args.join(" ") & ": " & describe(answer))
      check answer.code == 0
      check answer.errText.len == 0
      check ("runquota " & args[0]) in answer.outText
    # NOTHING CHANGED: no budget file written, no pin, no daemon started.
    check not fileExists(root / "budget.toml")
    check not fileExists(endpointDir / "runquotad.pin")
    check not fileExists(root / "absent.sock")

  test "--help after -- belongs to the wrapped command, not to runquota":
    # `run -- CMD --help` must not answer with runquota's help: the words
    # after `--` are the command's. With no daemon, `run` runs the command
    # standalone, so its own output shows it ran.
    when defined(posix):
      let answer = runCli("run", "--", "/bin/sh", "-c", "echo ran-it",
        "--help")
      checkpoint(describe(answer))
      check answer.code == 0
      check "ran-it" in answer.outText
      check "usage" notin answer.outText

  test "an unknown sub-verb of each verb with sub-verbs exits 2":
    let verbs = verbsWithSubVerbs()
    check verbs.len >= 8
    for verb in verbs:
      for tail in [@[], @["--help"]]:
        let answer = runCli(@[verb, "no-such-sub-verb"] & tail)
        checkpoint(verb & " no-such-sub-verb " & tail.join(" ") & ": " &
          describe(answer))
        check answer.code == 2
        check answer.outText.len == 0
        check ("runquota: unrecognised '" & verb &
          "' verb 'no-such-sub-verb'") in answer.errText
        check ("runquota " & verb) in answer.errText

  test "the stats refusal of an unknown sub-verb keeps exit 2":
    let answer = runCli("stats", "exprot")
    checkpoint(describe(answer))
    check answer.code == 2
    check answer.outText.len == 0
    check "unrecognised" in answer.errText
    check "exprot" in answer.errText

  test "a known verb given arguments it does not take is a usage error":
    for args in [@["sessions"], @["leases", "--bogus"], @["status", "now"],
                 @["daemon"], @["daemon", "status", "extra"],
                 @["observations"], @["explain"], @["stats-table", "a", "b"]]:
      let answer = runCli(args)
      checkpoint(args.join(" ") & ": " & describe(answer))
      check answer.code == 2
      check answer.outText.len == 0
      check ("runquota " & args[0]) in answer.errText

  test "every verb and sub-verb in the table is wired in the dispatcher":
    # Run each WITHOUT --help, with an argument no verb takes, so it is
    # refused before it acts. Whatever it answers, it must never reach the
    # dispatcher's "listed but not wired" branch: a table entry with no
    # dispatch would pass every --help case above and fail only here.
    # `daemon start` hands its arguments to runquotad, which refuses the
    # same argument before binding anything; its log goes to the scratch
    # directory rather than the per-user one. Its load inputs are pinned as
    # for every test that names a daemon launch
    # (`t_tests_pin_cpu_pressure`), though none should start here.
    for target in helpTargets():
      var args = target
      if target == @["daemon", "start"]:
        args.add(["--socket", root / "absent.sock", "--log-file",
          root / "wiring-runquotad.log"])
        args.add(pinnedCpuPressureArgs(root))
      args.add("--no-such-flag-for-wiring-test")
      let answer = runCli(args)
      checkpoint(args.join(" ") & ": " & describe(answer))
      check "is listed but not wired" notin answer.errText
      check "is listed but not wired" notin answer.outText
      check answer.code != 0 or target == @["nix-build-hook"] or
        target == @["stats-table"]
    check not fileExists(root / "absent.sock")

  test "--version names the version and what it was built from":
    # A copy, so that the case decides what is recorded beside the program.
    # 40 hexadecimal digits, in pieces: a whole one looks like a secret.
    const Commit = "0123456789" & repeat("abcdef0123", 3)
    let program = root / "versioned".addFileExt(ExeExt)
    copyFileWithPermissions(cliPath(), program)
    for (recorded, note) in [("", "(source commit not recorded)"),
        (Commit, "(source 0123456789ab)")]:
      if recorded.len > 0:
        writeFile(program & SourceCommitSuffix,
          imageDigestOf(program) & " " & recorded & "\n")
      let answer = runCapturedProcess(program, ["--version"], options = {})
      check answer.failure.len == 0
      check answer.exitCode == 0
      # Release checks and scripts read the first two words.
      check answer.output == "runquota " & versionString() & " " & note & "\n"
      check answer.error.len == 0

  delEnv("RUNQUOTA_SOCKET")
  delEnv("RUNQUOTA_USER_ENDPOINT_DIR")
  removeDir(root)
