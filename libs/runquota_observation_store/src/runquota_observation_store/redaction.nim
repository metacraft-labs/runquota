## Export: handing a store across a trust boundary with a redaction policy
## applied, and saying in the artifact which policy that was.
##
## The redaction rules export follows:
##
## * "Command-line fragments, workspace ids, branch names, and paths
##   disclose project structure."
## * "Export MUST apply a redaction policy, and MUST record which policy
##   was applied."
## * "Redaction status MUST be visible to readers of exported data."
## * "Redaction MUST be applied at export, not at capture. A local store is
##   as trusted as the machine it sits on, and redacting at capture would
##   destroy detail the owner is entitled to."
##
## The policy names are ``CLI/stats.md``'s: ``--redact=default|strict|none``.
##
## ---------------------------------------------------------------------
## THE LAST CLAUSE IS THE DESIGN, AND IT IS THE ONE AN IMPLEMENTATION GETS
## BACKWARDS
## ---------------------------------------------------------------------
##
## Capture is lossless. Export is where a trust boundary is crossed, and it
## is the only place a value is ever rewritten. An implementation that
## redacted on the way in would satisfy every "the export contains no
## paths" check while permanently destroying the detail its owner is
## entitled to — and no query afterwards could tell it had happened.
##
## Structurally, that rule is kept by this module writing to exactly one
## file: the destination it created. There is no statement anywhere below
## that names ``sourcePath`` as the target of a write; the source is read
## by ``vacuum into``, which takes a READ transaction, and by
## ``canonicalDigest``. ``tests/unit/t_observation_store_export.nim``
## asserts it from the outside, by digesting the local store before and
## after and requiring the two to be equal — the same canonical form
## backup/restore introduced, used here as an instrument for "nothing moved".
##
## Exporting onto the source itself is REFUSED rather than allowed to be
## the one redact-in-place path, because a caller who names one path twice
## has asked for exactly the thing the specification forbids.
##
## ---------------------------------------------------------------------
## HOW THE COPY IS MADE, AND WHY THE TRIGGER DANCE IS NOT OPTIONAL
## ---------------------------------------------------------------------
##
## ``vacuum into`` first, then rewrite the copy. That is ``backupTo``'s
## mechanism and it is here for ``backupTo``'s reason: it takes a read
## transaction, so a store being written by a live ``runquotad`` can be
## exported without stopping it.
##
## But ``executions`` carries the ``executions_immutable`` trigger,
## which aborts every ``update``, including the ones a redaction pass has
## to make to ``command_stats_id``. So the pass drops the copy's triggers,
## rewrites, and RE-CREATES THEM FROM THE SQL THE COPY ITSELF CARRIES in
## ``sqlite_master`` — not from a second copy of the DDL kept here, which
## would drift from ``schema.nim`` the first time a migration touched it.
## All of it is one transaction, so a killed export leaves a destination
## that either does not exist or has its triggers.
##
## The exported store is therefore still an observation store: openable,
## still immutable, and still mergeable by the receiver. That is the point
## of exporting rather than dumping — the receiving side's operation is
## ``merge``, and §"Redaction" is a subsection of the merge chapter.
##
## ---------------------------------------------------------------------
## WHAT IS REDACTED, AND THE TWO SHAPES IT COMES IN
## ---------------------------------------------------------------------
##
## **Value-shaped: paths.** A path can appear in ANY text cell, including
## columns the specification says are not paths — ``workspace_id`` is
## documented as "a stable id for the workspace, not a path" and ``tool``
## as "free-form, client-declared", and a client that puts a path in either
## has disclosed the project structure just the same. So path redaction is
## applied to every text cell of every table discovered from
## ``sqlite_master``, not to a list of columns somebody expected paths in.
## A column-scoped path rule would be the campaign's recurring defect in
## its purest form: the check placed where it was convenient rather than
## where the dangerous thing happens.
##
## **Column-shaped: the things whose category is known from the schema.**
## Branch names, workspace ids, command stats ids, revisions and profile
## names are spine columns RunQuota owns and can classify. Each is replaced
## WHOLE, by a token, rather than scanned — a branch is disclosing as a
## name and not only as a path, and ``command_stats_id`` is bounded to 64
## bytes so a rewriting that grew it would be rejected by its own check
## constraint.
##
## Tokens are ``[redacted:<category>:<16 hex>]`` over the SHA-256 of the
## value. Deterministic on purpose: the same path in two exports maps to
## the same token, so a receiver can still group and count by it, and two
## exports of one store are canonically identical, which is what keeps an
## export mergeable without duplicating rows.
##
## **AND THE LIMIT OF THAT, STATED RATHER THAN IMPLIED.** A plain digest is
## correlatable, which is the feature, and it is therefore NOT a defence
## against an attacker who guesses candidate paths and hashes them. A
## policy needing that needs a keyed digest, and the key is the exporting
## organisation's business rather than the store's. Nothing here pretends
## otherwise.
##
## ---------------------------------------------------------------------
## EXTENSION TABLES, WHERE OPACITY CONSTRAINS THE ANSWER
## ---------------------------------------------------------------------
##
## RunQuota MUST NOT interpret extension columns, so it cannot classify
## one as "a branch name" or "a command line" and redact it as such. The
## store specification's §"Redaction" settles what that blindness means at
## an export: "Blindness at a trust boundary resolves to redaction", and
## "redacting a column wholesale without reading it is not interpreting
## it". So:
##
## * Under ``default`` AND ``strict``, every non-key text value in an
##   ``ext_`` table is replaced wholesale by an ``extension`` token, without
##   being read. ``default`` is the policy an unqualified export selects, and
##   the specification requires that one to be the safe one; a path scan
##   alone would let a branch name or a command line with no separator in
##   it straight through, which is the identity the two real extensions
##   will hold. The join keys (``host_id``, ``execution_id``) are never
##   touched. Integers and reals — the durations and byte counts an export
##   exists to carry — are untouched under every policy.
## * Under ``none``, nothing is rewritten, as everywhere else.
##
## The test asserts both: a slashless branch name and command line in a
## product's own column survive ``none`` and are tokens under ``default``.
##
## ``carried_extension_rows.payload`` is redacted wholesale from
## ``default`` upward by the same rule, and for a second reason besides: a
## carried payload is a HEX rendering of somebody else's row, so even the
## path scanner is blind inside it. Blindness at a trust boundary resolves
## to redaction, not to "no paths were found". Decoding the payload to scan
## it would be possible — RunQuota wrote that rendering — but it would hand
## the receiver bytes the exporter never inspected, which is the thing an
## export is supposed to stop.
##
## ---------------------------------------------------------------------
## WHAT IS NEVER REDACTED, AND WHY THAT IS A LIMIT RATHER THAN A CHOICE
## ---------------------------------------------------------------------
##
## **Key columns.** Every column that is part of a table's primary key, or
## either end of a foreign key anywhere in the database, is left alone. A
## rewritten key is a broken join, and an exported store whose executions
## no longer reach their run or their hardware profile is one hardware qualification forbids
## the receiver from aggregating at all. The spine's ids are specified as
## opaque and machine-generated precisely so that this costs nothing —
## ``host_id`` "MUST NOT be a hostname" — and the four categories the
## specification names are none of them ids.
##
## It is still a hole if a client puts a path in a key, and the test says
## so out loud rather than leaving it to be discovered: the same path is
## asserted redacted in an ordinary column and NOT redacted in a key one.
## Closing it needs the tokens to be substituted on both sides of every
## foreign key inside one deferred-constraint transaction, which is a
## bigger change than this milestone's gate asks for.
##
## **Numbers.** Integers and reals are never touched under any policy.
## They are the durations, byte counts and exit statuses the export exists
## to carry; a policy that redacted them would produce an artifact with
## nothing in it, and the test's controls fail for exactly that reason.

import std/[options, os, strutils, sysrand, tables]

import ./canonical, ./extensions, ./schema, ./sha256, ./sqlite_cli, ./store,
  ./types

type
  RedactionPolicy* = enum
    ## ``CLI/stats.md``'s ``--redact=default|strict|none``.
    rpNone = "none"
    rpDefault = "default"
    rpStrict = "strict"
    rpCi = "ci"
      ## The fleet's policy for the artifacts of service and agent accounts
      ## (docs/database.md, "Shipping to the fleet store"): `default` less
      ## its exemptions. It keeps the command id, branch, workspace, project
      ## name and entry point, repository remote and task name, extension
      ## columns their declaration marks releasable, and the names of the
      ## owners the caller lists (service accounts); the path scan still
      ## runs on every kept text. Applied only by the fleet export: no CLI
      ## offers it.

  RedactionCategory* = enum
    rcPath = "path"
      ## An absolute path, anywhere in any text cell.
    rcRelativePath = "relative-path"
      ## A slash-bearing token that is not rooted. ``strict`` only: it
      ## over-redacts by construction, which is what ``strict`` is for.
    rcBranch = "branch"
    rcWorkspace = "workspace"
    rcCommand = "command"
      ## ``executions.command_stats_id``: opaque to RunQuota, assigned by
      ## the client while constructing its action graph, and therefore the
      ## spine's carrier of command-line shape.
    rcRevision = "revision"
    rcProfile = "profile"
    rcOwnerName = "owner-name"
      ## ``users.name``: an account's display name (``DOMAIN\user``, or a
      ## login name). It names a person, which no other spine column does.
    rcOwnerPrincipal = "owner-principal"
      ## ``users.principal`` when ``principal_kind`` is ``sid``: a Windows
      ## account's SID, which names the account and its domain as a name
      ## does. A ``uid`` principal is the decimal uid, which ``owner_uid``
      ## already equals, so it is never redacted: that would hide nothing.
      ## Merge treats a redacted principal as the weaker side (``merge``).
    rcProject = "project"
      ## ``projects.name`` (schema 12; ``runs.project`` before it) and
      ## ``runs.entry_point`` (schema 8): the names of a
      ## project and of the entry point a session ran under, replaced whole
      ## by ``default`` and ``strict``. A project name is usually a
      ## directory or repository name and an entry point can be a CI job
      ## name: they disclose project structure as a workspace id does, and
      ## the replay reads neither (it keys on run and execution ids), so the
      ## safe default costs the export nothing.
    rcExtension = "extension"
      ## A text value in a product-owned or carried row, replaced whole
      ## because RunQuota may not read it.
    rcRepository = "repository"
      ## ``repositories.canonical_remote`` (schema 12): a repository's
      ## remote. Its id is kept under ``default``, and is a content address
      ## of a guessable value, so a ``default`` export MUST NOT be
      ## described as hiding which repositories it covers.
    rcTask = "task"
      ## ``tasks.name`` (schema 12): a suite and test name, an action's
      ## identity. Same reasoning as ``rcRepository``.

  ExportOutcome* = enum
    xoExported = "exported"
    xoUnavailable = "unavailable"
    xoSourceUnreadable = "source-unreadable"
    xoDestinationExists = "destination-exists"
    xoDestinationIsSource = "destination-is-source"
    xoFailed = "failed"

  RedactionCounts* = array[RedactionCategory, int64]

  ExportReport* = object
    outcome*: ExportOutcome
    detail*: string
    policy*: RedactionPolicy
    categories*: set[RedactionCategory]
      ## Which categories the policy ACTIVATED, independently of whether
      ## any value matched. A reader needs the difference between "this
      ## policy does not redact branches" and "it does, and there were
      ## none".
    counts*: RedactionCounts
    cellsRewritten*: int64
    sourceDigest*: string
      ## The canonical digest of the source AS IT WAS EXPORTED. Recorded so
      ## a reader can pin the artifact to a source state; it discloses
      ## nothing, being a hash of a store it does not carry.

  ExportManifest* = object
    ## What ``export_manifest`` says, read back.
    present*: bool
      ## The table is there at all. ``false`` for a local store, which has
      ## never been exported and therefore has nothing to declare.
    ok*: bool
      ## The manifest is present AND readable. A present-but-unreadable
      ## manifest is a third state and must not read as either of the
      ## others.
    detail*: string
    format*: string
    policy*: RedactionPolicy
    policyText*: string
      ## Verbatim, so a policy name this build does not know is reported as
      ## itself rather than defaulting to one that happens to parse.
    categories*: set[RedactionCategory]
    counts*: RedactionCounts
    cellsRewritten*: int64
    sourceDigest*: string

const
  exportManifestTable* = "export_manifest"
    ## Written into the DESTINATION only, and deliberately not part of the
    ## migration ladder: a local store must not grow a table whose only
    ## purpose is to be empty. Its absence is therefore itself a fact — a
    ## store with no manifest has not been exported.

  exportManifestFormat* = "runquota-export-manifest/1"

  redactionTokenPrefix* = "[redacted:"

  pathRunChars* = {'a'..'z', 'A'..'Z', '0'..'9', '/', '\\', '.', '_', '-',
                   '~', '+'}
    ## The characters a path run is made of. Deliberately excludes the
    ## separators values are packed with elsewhere (``:``, ``=``, ``#``,
    ## ``|``, whitespace, quotes), so a run never swallows the structure
    ## around it. A Windows drive letter is picked up by looking BACK from
    ## a run that starts with a separator, since ``:`` is not in this set.

  extensionKeyColumns* = [keyHostColumn, keyExecutionColumn]
    ## Never redacted, under any policy: they are the join to the spine,
    ## and an extension row that cannot be joined is a row the receiver
    ## cannot use for anything at all.

  spineColumnCategories*: array[12, (string, string, RedactionCategory)] = [
    ("runs", "workspace_id", rcWorkspace),
    ("runs", "git_branch", rcBranch),
    ("runs", "git_commit", rcRevision),
    # A benchmark record's claimed ref and commit, as a run's (schema 18).
    ("benchmark_records", "git_ref", rcBranch),
    ("benchmark_records", "git_commit", rcRevision),
    ("runs", "profile", rcProfile),
    ("executions", "command_stats_id", rcCommand),
    ("users", "name", rcOwnerName),
    ("projects", "name", rcProject),
    ("runs", "entry_point", rcProject),
    ("repositories", "canonical_remote", rcRepository),
    ("tasks", "name", rcTask)
  ]
    ## ``users.principal`` is not in this table because it is redacted on
    ## a condition of its row, not as a column: only a SID
    ## (``rcOwnerPrincipal``, applied by ``redactCopy``). The owner id is an
    ## integer and never redacted, and a Windows owner id is derived from
    ## the SID; SIDs are enumerable, so hashing candidates can still
    ## reverse it. The token stops casual disclosure, not that.

proc activeCategories*(policy: RedactionPolicy): set[RedactionCategory] =
  ## The one place a policy is turned into a set of categories.
  case policy
  of rpNone:
    {}
  of rpDefault:
    # `rcExtension` is here because `default` is the policy an unqualified
    # export selects, and §"Redaction" makes that the safe one: extension
    # text RunQuota may not read is redacted, not passed through. See the
    # module header.
    {rcPath, rcBranch, rcWorkspace, rcCommand, rcOwnerName,
     rcOwnerPrincipal, rcProject, rcExtension, rcRepository, rcTask}
  of rpStrict:
    {rcPath, rcRelativePath, rcBranch, rcWorkspace, rcCommand, rcRevision,
     rcProfile, rcOwnerName, rcOwnerPrincipal, rcProject, rcExtension,
     rcRepository, rcTask}
  of rpCi:
    # `default` less the columns the fleet's dashboards group by. The owner
    # name and extension text stay active and are exempted row by row and
    # column by column in `redactCopy`.
    {rcPath, rcOwnerName, rcOwnerPrincipal, rcExtension}

proc parseRedactionPolicy*(text: string): Option[RedactionPolicy] =
  for policy in RedactionPolicy:
    if $policy == text:
      return some(policy)
  none(RedactionPolicy)

proc redactionToken*(category: RedactionCategory; value: string): string =
  ## Stable, category-qualified, and short enough that a redacted
  ## ``command_stats_id`` still fits the protocol's 64-byte bound.
  ##
  ## The category is part of the digested input, so the same string
  ## appearing as a branch and as a path does not produce one token that
  ## quietly asserts they are the same fact.
  redactionTokenPrefix & $category & ":" &
    sha256Hex($category & "\0" & value)[0 ..< 16] & "]"

proc redactPathsIn*(value: string; includeRelative: bool;
                    counts: var RedactionCounts): string =
  ## Rewrites every path-shaped run in ``value``.
  ##
  ## Runs, not whole values: a command fragment or a log line carries a
  ## path inside other text, and replacing the whole cell would destroy
  ## the part that is not disclosing anything.
  result = ""
  var i = 0
  while i < value.len:
    if value[i] notin pathRunChars:
      result.add(value[i])
      inc i
      continue
    var j = i
    while j < value.len and value[j] in pathRunChars:
      inc j
    let run = value[i ..< j]
    var start = i
    var category = rcPath
    var redact = false
    if run.len > 1 and (run[0] == '/' or run[0] == '\\'):
      redact = true
      # A Windows path arrives as `C:\...`; `:` is not a run character, so
      # the run starts at the separator and the drive is two characters
      # behind it. Take them into the token rather than leaving `C:` in
      # front of it.
      if i >= 2 and value[i - 1] == ':' and
          value[i - 2] in {'a'..'z', 'A'..'Z'} and
          (i == 2 or value[i - 3] notin pathRunChars):
        start = i - 2
        result.setLen(result.len - 2)
    elif run.len > 2 and run[0] == '~' and (run[1] == '/' or run[1] == '\\'):
      redact = true
    elif includeRelative and run.len > 1 and
        ('/' in run or '\\' in run):
      redact = true
      category = rcRelativePath
    if redact:
      result.add(redactionToken(category, value[start ..< j]))
      counts[category] += 1
    else:
      result.add(run)
    i = j

proc columnCategory*(table, column: string;
                     active: set[RedactionCategory]): Option[
                         RedactionCategory] =
  ## The wholesale category for one column, if the policy activated it.
  for entry in spineColumnCategories:
    if entry[0] == table and entry[1] == column and entry[2] in active:
      return some(entry[2])
  if rcExtension in active and table.startsWith(extensionTablePrefix) and
      column notin extensionKeyColumns:
    return some(rcExtension)
  # The carried payload is opaque HEX. The path scanner cannot see into it
  # under ANY policy, so it is redacted from `default` upward rather than
  # certified clean by a scan that was structurally unable to find
  # anything. See the module header.
  if table == carriedExtensionTable and column == "payload" and
      active.len > 0:
    return some(rcExtension)
  none(RedactionCategory)

proc hexBytes(hex: string): string =
  result = newStringOfCap(hex.len div 2)
  var i = 0
  while i + 1 < hex.len:
    result.add(char(parseHexInt(hex[i .. i + 1])))
    i += 2

proc hmacSha256Hex*(key, message: string): string =
  ## HMAC-SHA-256 (RFC 2104, https://www.rfc-editor.org/rfc/rfc2104), in
  ## lowercase hex. The key is at most one 64-byte block here (a strict
  ## export draws 32 random bytes), so it is never hashed first.
  const blockSize = 64
  var k = key
  if k.len > blockSize:
    k = hexBytes(sha256Hex(k))
  k.setLen(blockSize)
  var inner = newString(blockSize)
  var outer = newString(blockSize)
  for i in 0 ..< blockSize:
    inner[i] = char(ord(k[i]) xor 0x36)
    outer[i] = char(ord(k[i]) xor 0x5c)
  sha256Hex(outer & hexBytes(sha256Hex(inner & message)))

const identityContentCategories* = {rcRepository, rcTask, rcProject}
  ## The categories whose values an identity id is computed from (or, for
  ## ``runs.entry_point``, sit beside one). A ``strict`` export keys their
  ## tokens as it keys the ids.

proc keyedRedactionToken*(key: string; category: RedactionCategory;
                          value: string): string =
  ## ``redactionToken`` under an export's key: the same shape, but a digest
  ## nobody without the key can recompute. An unkeyed token is a hash of a
  ## guessable value -- a test name, a remote, a project name -- so it
  ## would undo what keying the ids does, and it would join two exports.
  redactionTokenPrefix & $category & ":" &
    hmacSha256Hex(key, $category & "\0" & value)[0 ..< 16] & "]"

proc redactCell*(table, column, value: string;
                 active: set[RedactionCategory];
                 counts: var RedactionCounts;
                 strictKey = ""): string =
  ## One text cell, rewritten. Returns the value unchanged when nothing
  ## applies, which is what lets the pass write only the cells it moved.
  ## ``strictKey`` is a ``strict`` export's key; with it, the identity
  ## content categories are keyed (``keyedRedactionToken``).
  let wholesale = columnCategory(table, column, active)
  if wholesale.isSome:
    counts[wholesale.get] += 1
    if strictKey.len > 0 and wholesale.get in identityContentCategories:
      return keyedRedactionToken(strictKey, wholesale.get, value)
    return redactionToken(wholesale.get, value)
  if rcPath notin active:
    return value
  redactPathsIn(value, rcRelativePath in active, counts)

proc textCellExpression(column: string): string =
  ## Only TEXT cells are candidates. Integers, reals, blobs and NULL are
  ## rendered as the null marker and skipped: rewriting a NULL would invent
  ## a value where the store deliberately records that nobody said, and
  ## rewriting a number would destroy the statistic the export exists to
  ## carry.
  let quoted = quoteIdentifier(column)
  "case when typeof(" & quoted & ") = 'text' then 'x' || hex(" & quoted &
    ") else '" & nullMarker & "' end"

proc keyReference*(table, column: string): string =
  table & canonicalFieldSeparator & column

proc linesOf(path, sql: string; detail: var string): seq[string] =
  let outcome = runSqlite(path, sql)
  if not outcome.ok:
    detail = outcome.error.strip()
    if detail.len == 0:
      detail = "sqlite3 exited " & $outcome.exitCode
    return @[]
  for line in outcome.output.splitLines():
    if line.len > 0:
      result.add(line)

proc manifestStatement(report: ExportReport): string =
  ## The manifest, as one ``create``/``insert`` batch.
  ##
  ## Key/value rather than a wide row, so a later category is a new key and
  ## not a migration of a table that only ever lives inside an artifact.
  ## ``policy.categories`` is written even when empty, because "no
  ## categories" is the honest description of ``none`` and its ABSENCE
  ## would be indistinguishable from a manifest that never recorded them.
  var categories: seq[string] = @[]
  for category in RedactionCategory:
    if category in report.categories:
      categories.add($category)
  var sql = "drop table if exists " & exportManifestTable & ";\n" &
    "create table " & exportManifestTable & " (\n" &
    "  key text primary key,\n" &
    "  value text not null\n);\n"
  proc put(key, value: string) =
    sql.add("insert into " & exportManifestTable & " (key, value) values (" &
      encodeText(key) & ", " & encodeText(value) & ");\n")
  put("format", exportManifestFormat)
  put("policy", $report.policy)
  put("policy.categories", categories.join(","))
  put("source_digest", report.sourceDigest)
  put("cells_rewritten", $report.cellsRewritten)
  for category in RedactionCategory:
    if category in report.categories:
      put("redacted." & $category, $report.counts[category])
  sql

proc protectedColumns*(path: string; detail: var string): seq[string] =
  ## Every ``<table>#<column>`` a rewrite must not touch: primary keys, and
  ## both ends of every foreign key in the database.
  ##
  ## DISCOVERED, never listed — the same rule ``canonical.nim`` follows and
  ## for the same reason. An extension table arrives with its own keys, a
  ## later migration may add one, and a hardcoded list would protect
  ## exactly the schema somebody wrote down and silently break the rest.
  ##
  ## The names are hex-encoded on the way out so the separator can never
  ## appear inside one.
  const queries = [
    "select hex(m.name) || '" & canonicalFieldSeparator & "' || hex(i.name) " &
      "from sqlite_master m, pragma_table_info(m.name) i where " &
      "m.type = 'table' and substr(m.name, 1, 7) <> 'sqlite_' and i.pk > 0;",
    "select hex(m.name) || '" & canonicalFieldSeparator &
      "' || hex(f.\"from\") from sqlite_master m, " &
      "pragma_foreign_key_list(m.name) f where m.type = 'table' and " &
      "substr(m.name, 1, 7) <> 'sqlite_';",
    "select hex(f.\"table\") || '" & canonicalFieldSeparator &
      "' || hex(f.\"to\") from sqlite_master m, " &
      "pragma_foreign_key_list(m.name) f where m.type = 'table' and " &
      "substr(m.name, 1, 7) <> 'sqlite_' and f.\"to\" is not null;"
  ]
  for query in queries:
    for line in linesOf(path, query, detail):
      let parts = line.split(canonicalFieldSeparator)
      if parts.len != 2:
        continue
      let entry = keyReference(parseHexStr(parts[0]), parseHexStr(parts[1]))
      if entry notin result:
        result.add(entry)
    if detail.len > 0:
      return @[]

const strictRekeyedColumns = [
  ("repositories", "repository_id"), ("tasks", "task_id"),
  ("tasks", "repository_id"), ("executions", "task_id"),
  ("projects", "project_id"), ("runs", "project_id")]
  ## Every column holding a repository, task or project id: a ``strict``
  ## export rewrites them all together, so the ids still join inside the
  ## export and nowhere else.

proc drawStrictKey(detail: var string): string =
  ## A key for one ``strict`` export, discarded with it.
  try:
    result = cast[string](urandom(32))
  except CatchableError as error:
    detail = "cannot draw a strict export key: " & error.msg
    return ""
  if result.len != 32:
    detail = "cannot draw a strict export key"
    return ""

proc strictRekeyStatements(path, key: string; detail: var string): string =
  ## The updates that replace every repository, task and project id in the
  ## copy by ``hmac:`` and an HMAC-SHA-256 under a key drawn for this
  ## export and then discarded (schema 12, "The identity chain"). A content
  ## address of a guessable value is not anonymous -- anyone can hash
  ## candidate remotes and names -- and ``strict`` is for handing data out.
  ## The foreign keys are deferred by the caller's transaction, so the
  ## referencing columns may be rewritten in any order.
  var ids: seq[string] = @[]
  for (table, column) in [("repositories", "repository_id"),
                          ("tasks", "task_id"), ("projects", "project_id")]:
    for line in linesOf(path, "select hex(" & column & ") from " & table &
        " where " & column & " is not null;", detail):
      ids.add(parseHexStr(line))
    if detail.len > 0:
      return ""
  for id in ids:
    let keyed = "hmac:" & hmacSha256Hex(key, id)
    for (table, column) in strictRekeyedColumns:
      result.add("update " & table & " set " & column & " = " &
        encodeText(keyed) & " where " & column & " = " & encodeText(id) &
        ";\n")

proc rowIdOf(field: string): BiggestInt =
  ## A row's rowid as the text pass reads it; -1 when it is not an integer
  ## (a column shadowing `rowid`), which matches no kept row.
  try: parseBiggestInt(field)
  except ValueError: -1

proc releasableByTable(path: string): Table[string, seq[string]] =
  ## The columns each extension table's recorded ladder marks releasable,
  ## read from the copy's own registry: the statement travels with the rows.
  ##
  ## THE READ LEAVES NO CONNECTION OPEN ON ``path``. ``readExtensionRegistry``
  ## reads through a POOLED connection, which the pool keeps open once the
  ## read is done. ``path`` is a copy its caller goes on to rename (the fleet
  ## export publishes its ``.partial`` by ``moveFile``) or to delete (every
  ## failed export removes it), and Windows refuses to rename or delete a
  ## file any handle still holds open, where POSIX does not care. So the
  ## connection this read opened is closed here, by the reader that opened
  ## it. Every other read of the copy runs on a fresh connection that is
  ## closed when it ends (``runSqlite`` with SQL text).
  try:
    for row in readExtensionRegistry(ObservationStore(path: path,
        status: ssOpen)):
      let columns = releasableColumns(row)
      if columns.len > 0:
        result[row.tableName] = columns
  finally:
    closePooledConnections(path)

proc rowIdsOf(path, sql: string; detail: var string): seq[BiggestInt] =
  for line in linesOf(path, sql, detail):
    let id = rowIdOf(line)
    if id >= 0:
      result.add(id)

proc redactCopy(path: string; active: set[RedactionCategory];
                report: var ExportReport;
                keepOwnerNames: openArray[int64] = [];
                classOwners: openArray[int64] = []): bool =
  ## The rewriting pass over the destination. Returns false with the reason
  ## in ``report.detail``. Under ``ci``, the names of the owners in
  ## ``keepOwnerNames`` and the releasable extension columns are exempted,
  ## and what ``ci`` keeps it keeps for ``classOwners`` alone: a run of any
  ## other owner (a parent the artifact carries for an execution, since a
  ## run can name another owner), and a project only such runs name, are
  ## redacted as ``default`` redacts them.
  var detail = ""
  var releasable = initTable[string, seq[string]]()
  var keptNameRows: seq[BiggestInt] = @[]
  var foreignRunRows: seq[BiggestInt] = @[]
  var foreignProjectRows: seq[BiggestInt] = @[]
  if report.policy == rpCi:
    var owners: seq[string] = @[]
    for owner in classOwners:
      owners.add($owner)
    let ownerList = "(" & (if owners.len > 0: owners.join(", ") else: "null") &
      ")"
    foreignRunRows = rowIdsOf(path, "select rowid from runs where " &
      "owner_uid is null or owner_uid not in " & ownerList & ";", detail)
    if detail.len == 0:
      foreignProjectRows = rowIdsOf(path, "select rowid from projects where " &
        "project_id not in (select project_id from runs where project_id " &
        "is not null and owner_uid in " & ownerList & ");", detail)
    if detail.len > 0:
      report.detail = detail
      return false
    releasable = releasableByTable(path)
    # `users` rows by rowid whose owner's name `ci` keeps. The owner id is
    # an integer, which the text pass below renders as NULL, so it is read
    # here.
    for line in linesOf(path, "select rowid || '|' || owner_uid from users;",
        detail):
      let parts = line.split('|')
      if parts.len == 2:
        try:
          if parseBiggestInt(parts[1]) in keepOwnerNames:
            keptNameRows.add(parseBiggestInt(parts[0]))
        except ValueError:
          discard
    if detail.len > 0:
      report.detail = detail
      return false

  let protected = protectedColumns(path, detail)
  if detail.len > 0:
    report.detail = detail
    return false

  # THE TRIGGERS COME OFF AND GO BACK ON, from the copy's own SQL. The
  # separator is safe because both fields are hex.
  let triggers = linesOf(path,
    "select hex(name) || '" & canonicalFieldSeparator & "' || hex(sql) " &
    "from sqlite_master where type = 'trigger' and sql is not null;", detail)
  if detail.len > 0:
    report.detail = detail
    return false

  let tables = linesOf(path,
    "select name from sqlite_master where type = 'table' and " &
    "substr(name, 1, 7) <> 'sqlite_' order by name;", detail)
  if detail.len > 0:
    report.detail = detail
    return false

  # EVERY TABLE'S COLUMNS IN ONE `sqlite3` RUN, not one run per table: a
  # run is a process spawn, which is what this pass costs, and on a loaded
  # host a spawn is hundreds of milliseconds (see `canonicalDump`). Names
  # are hex on the way out, so the separator cannot occur inside one.
  var columnsOf = initTable[string, seq[string]]()
  for line in linesOf(path,
      "select hex(m.name) || '" & canonicalFieldSeparator &
        "' || hex(i.name) from sqlite_master m, pragma_table_info(m.name) i " &
        "where m.type = 'table' and substr(m.name, 1, 7) <> 'sqlite_' " &
        "order by m.name, i.cid;", detail):
    let parts = line.split(canonicalFieldSeparator)
    if parts.len != 2:
      report.detail = "unreadable column listing"
      return false
    columnsOf.mgetOrPut(parseHexStr(parts[0]), @[]).add(parseHexStr(parts[1]))
  if detail.len > 0:
    report.detail = detail
    return false

  # A STRICT EXPORT'S KEY is drawn before the cells are rewritten: the
  # identity content cells are tokenized under it, and the ids rekeyed
  # under it below.
  var strictKey = ""
  if report.policy == rpStrict:
    strictKey = drawStrictKey(detail)
    if detail.len > 0:
      report.detail = detail
      return false

  var updates = ""
  for table in tables:
    let columns = columnsOf.getOrDefault(table)
    var expressions: seq[string] = @[]
    for column in columns:
      expressions.add(textCellExpression(column))
    if expressions.len == 0:
      continue
    let rows = linesOf(path, "select rowid, " & expressions.join(", ") &
      " from " & quoteIdentifier(table) & ";", detail)
    if detail.len > 0:
      # A table without a rowid cannot be addressed for rewriting, and an
      # export that silently SKIPPED it would report a policy it had not
      # applied everywhere. Refuse instead.
      report.detail = "cannot read rows of " & table & ": " & detail
      return false
    for line in rows:
      let fields = line.split('|')
      if fields.len != columns.len + 1:
        report.detail = "unreadable row in " & table
        return false
      var assignments: seq[string] = @[]
      # Under `ci`, another owner's run and a project only such runs name
      # are this pass's `default` rows.
      let rowActive =
        if (table == "runs" and rowIdOf(fields[0]) in foreignRunRows) or
            (table == "projects" and rowIdOf(fields[0]) in
              foreignProjectRows):
          activeCategories(rpDefault)
        else:
          active
      # A SID principal is redacted on a condition of its row
      # (`rcOwnerPrincipal`): find this row's principal kind first.
      var principalKind = ""
      if table == "users":
        let kindAt = columns.find("principal_kind")
        if kindAt >= 0 and not isNullField(fields[kindAt + 1]):
          principalKind = decodeText(fields[kindAt + 1])
      for index, column in columns:
        let field = fields[index + 1]
        if isNullField(field):
          continue
        if keyReference(table, column) in protected:
          continue
        let value = decodeText(field)
        var rewritten: string
        if table == "users" and column == "name" and
            rowIdOf(fields[0]) in keptNameRows:
          # A listed service account's login, which names no person.
          continue
        if table in releasable and column in releasable[table]:
          # The owning product's statement that this column carries no
          # path, branch or command shape: kept, but the path scan still
          # runs, which costs nothing when the statement is true.
          let scanned = redactCell(table, column, value,
            active - {rcExtension}, report.counts, strictKey)
          if scanned != value:
            report.cellsRewritten += 1
            assignments.add(quoteIdentifier(column) & " = " &
              encodeText(scanned))
          continue
        if table == "users" and column == "principal":
          rewritten = value
          if principalKind == "sid" and rcOwnerPrincipal in active:
            report.counts[rcOwnerPrincipal] += 1
            rewritten =
              if strictKey.len > 0:
                keyedRedactionToken(strictKey, rcOwnerPrincipal, value)
              else:
                redactionToken(rcOwnerPrincipal, value)
        else:
          rewritten = redactCell(table, column, value, rowActive,
            report.counts, strictKey)
        if rewritten != value:
          report.cellsRewritten += 1
          assignments.add(quoteIdentifier(column) & " = " &
            encodeText(rewritten))
      if assignments.len > 0:
        # THE ROW ID IS PARSED, NEVER PASTED. A table may hold a column that
        # shadows `rowid` (an extension table written before such names
        # were reserved), and then `fields[0]` is that column's text, which
        # a client wrote. Only an integer is written back into the SQL.
        var rowId: BiggestInt
        try:
          rowId = parseBiggestInt(fields[0])
        except ValueError:
          report.detail = "a row of " & table & " has no integer rowid"
          return false
        updates.add("update " & quoteIdentifier(table) & " set " &
          assignments.join(", ") & " where rowid = " & $rowId & ";\n")

  # A STRICT EXPORT REKEYS THE IDENTITY IDS, after the cell rewrites (which
  # never touch a key column) and inside the same transaction, with the
  # foreign keys deferred so a referencing column may change before or
  # after the row it names.
  var rekey = ""
  if report.policy == rpStrict:
    rekey = strictRekeyStatements(path, strictKey, detail)
    if detail.len > 0:
      report.detail = detail
      return false

  # CHECK CONSTRAINTS ARE NOT EVALUATED for the rewrite. An extension
  # column declared with `allowed` values carries `check (col in (...))`,
  # and its text is replaced by a redaction token like every other
  # extension text, which no such list contains. Evaluated, the check
  # would fail the whole pass, and every export of a store holding such a
  # row would fail with it (for the fleet export, the same range on every
  # retry). The copy is a redacted artifact, not a store anything writes
  # to, so the constraint has nothing left to protect in it.
  # https://sqlite.org/pragma.html#pragma_ignore_check_constraints
  var sql = "pragma ignore_check_constraints = on;\nbegin immediate;\n" &
    "pragma defer_foreign_keys = on;\n"
  for line in triggers:
    let parts = line.split(canonicalFieldSeparator)
    if parts.len != 2:
      report.detail = "unreadable trigger definition"
      return false
    sql.add("drop trigger " & quoteIdentifier(parseHexStr(parts[0])) & ";\n")
  sql.add(updates)
  sql.add(rekey)
  for line in triggers:
    let parts = line.split(canonicalFieldSeparator)
    sql.add(parseHexStr(parts[1]) & ";\n")
  sql.add("commit;\n")

  let outcome = runSqlite(path, sql)
  if not outcome.ok:
    report.detail = outcome.error.strip()
    if report.detail.len == 0:
      report.detail = "sqlite3 exited " & $outcome.exitCode
    return false
  true

proc redactArtifactInPlace*(path: string; policy: RedactionPolicy;
                            extra: openArray[(string, string)];
                            keepOwnerNames: openArray[int64] = [];
                            classOwners: openArray[int64] = []):
                            ExportReport =
  ## Applies ``policy`` to an artifact someone else built at ``path`` (the
  ## fleet export, ``fleet.nim``), records the manifest with the ``extra``
  ## keys beside the export's own, and compacts the file. The same pass as
  ## ``exportObservationStore``'s, on a file that is not a store copy: no
  ## source digest, because the artifact is a selection, not a whole store.
  ## Never raises.
  result = ExportReport(outcome: xoFailed, detail: "", policy: policy,
    categories: activeCategories(policy), cellsRewritten: 0, sourceDigest: "")
  if not fileExists(path):
    result.detail = "no such artifact: " & path
    return
  if result.categories.len > 0:
    if not redactCopy(path, result.categories, result, keepOwnerNames,
        classOwners):
      return
  var manifest = manifestStatement(result)
  for (key, value) in extra:
    manifest.add("insert into " & exportManifestTable & " (key, value) " &
      "values (" & encodeText(key) & ", " & encodeText(value) & ");\n")
  if not runSqlite(path, manifest).ok:
    result.detail = "could not record the applied policy"
    return
  # Compacted for the same reason as a full export: a replaced cell's old
  # bytes must not survive in a free page of the file that is shipped.
  if not runSqlite(path, "vacuum;").ok:
    result.detail = "could not compact " & path
    return
  result.outcome = xoExported

proc fleetTablesDropStatement(path: string): string =
  ## The daemon-owned fleet tables and their journal triggers, dropped from
  ## a full export's copy: the ship journal, the cursor, consent and the
  ## pruned counts describe this host's shipping and are never exported
  ## (docs/database.md, "Shipping to the fleet store"); benchmark records
  ## (schema 18) carry the CI job's token, and travel only to the hub.
  let triggers = runSqlite(path,
    "select hex(name) from sqlite_master where type = 'trigger' and " &
    "substr(name, -15) = '__fleet_journal';")
  for line in triggers.output.splitLines():
    if line.len > 0:
      result.add("drop trigger if exists " & quoteIdentifier(
        parseHexStr(line)) & ";\n")
  for table in ["ship_journal", "fleet_shipping", "fleet_consent",
                "fleet_erasure", "fleet_unshipped_pruned",
                "benchmark_results", "benchmark_records"]:
    result.add("drop table if exists " & table & ";\n")

proc exportObservationStore*(sourcePath, destinationPath: string;
                             policy: RedactionPolicy): ExportReport =
  ## Writes a redacted copy of ``sourcePath`` to ``destinationPath``.
  ## Never raises. The source is never written.
  result = ExportReport(outcome: xoFailed, detail: "", policy: policy,
    categories: activeCategories(policy), cellsRewritten: 0, sourceDigest: "")

  if not sqliteToolAvailable():
    result.outcome = xoUnavailable
    result.detail = sqliteLibraryReport()
    return
  if not fileExists(sourcePath):
    result.outcome = xoSourceUnreadable
    result.detail = "no such database: " & sourcePath
    return
  if absolutePath(sourcePath) == absolutePath(destinationPath):
    # BEFORE the "already exists" check, and the order is the point: a
    # caller naming one path twice has asked for redaction IN PLACE, which
    # is the one thing the specification forbids, and it must hear that
    # rather than the generic refusal it would otherwise collide with.
    result.outcome = xoDestinationIsSource
    result.detail = "refusing to export a store onto itself"
    return
  if fileExists(destinationPath):
    # Same refusal as ``backupTo``: an export that overwrote would make
    # "the artifact I sent" depend on what was there before.
    result.outcome = xoDestinationExists
    result.detail = "destination already exists: " & destinationPath
    return

  let integrity = runSqlite(sourcePath, "pragma quick_check;")
  if not integrity.ok or integrity.output.strip() != "ok":
    result.outcome = xoSourceUnreadable
    result.detail = "source is not a readable database"
    return

  let dump = canonicalDump(sourcePath)
  if not dump.ok:
    result.outcome = xoSourceUnreadable
    result.detail = dump.detail
    return
  result.sourceDigest = dump.digest

  if not runSqlite(sourcePath,
      "vacuum into " & encodeText(destinationPath) & ";").ok:
    result.outcome = xoFailed
    result.detail = "could not write " & destinationPath
    return

  let fleetDrops = fleetTablesDropStatement(destinationPath)
  if fleetDrops.len > 0 and not runSqlite(destinationPath, fleetDrops).ok:
    result.outcome = xoFailed
    result.detail = "could not drop the fleet tables from the copy"
    removeFile(destinationPath)
    return

  if result.categories.len > 0:
    if not redactCopy(destinationPath, result.categories, result):
      result.outcome = xoFailed
      removeFile(destinationPath)
      return

  if not runSqlite(destinationPath, manifestStatement(result)).ok:
    result.outcome = xoFailed
    result.detail = "could not record the applied policy"
    removeFile(destinationPath)
    return

  # THE ARTIFACT IS VACUUMED LAST, AND THIS IS DEFENCE IN DEPTH RATHER
  # THAN A LOAD-BEARING STEP — MEASURED, NOT ASSUMED. The worry is real in
  # principle: an `update` can leave the cell it replaced in a page's free
  # space, so the bytes of a redacted path would still be in the file that
  # gets shipped even though no query returns them. `vacuum` rebuilds the
  # database into tightly packed pages, and the test reads the whole FILE
  # rather than trusting the query layer to speak for it.
  #
  # But removing this call is NOT detectable by that test: 0 of 10 runs.
  # The reason is a property of the `sqlite3` BINARY ON PATH rather than
  # of the export. `secure_delete` zeroes freed in-page content, so the
  # residue never arises — and it is a COMPILE-TIME default
  # (`SQLITE_SECURE_DELETE`), not something SQLite guarantees. The two
  # builds on the host this was measured on disagree about it: Apple's
  # `/usr/bin/sqlite3` reports 2 (FAST) and carries no such compile
  # option, nixpkgs' reports 1 (ON) and passes the flag explicitly. A
  # build that passes neither reports 0.
  #
  # SO THE CALL IS LOAD-BEARING AND THE TEST IS BLIND, WHICH IS NOT THE
  # SAME CONCLUSION AS THE CALL BEING UNNECESSARY. Measured both ways:
  # forcing `pragma secure_delete = 0` into the CLI preamble AND removing
  # this `vacuum` turns the export test red 5 of 5, with the fixture's
  # secrets recovered out of the artifact's free pages by the whole-file
  # scan; restoring the `vacuum` with `secure_delete` still 0 turns it
  # green again 5 of 5. `sqlite_cli.nim` resolves the tool through PATH,
  # so which build runs is a deployment fact this module cannot see.
  if not runSqlite(destinationPath, "vacuum;").ok:
    result.outcome = xoFailed
    result.detail = "could not compact " & destinationPath
    removeFile(destinationPath)
    return

  result.outcome = xoExported

proc readExportManifest*(path: string): ExportManifest =
  ## What an artifact says about itself. Never raises.
  ##
  ## Three outcomes, and a reader needs all three: no manifest at all (a
  ## store that was never exported), a manifest that cannot be read, and a
  ## manifest naming a policy. A single "policy" string with an empty value
  ## for the first two would let an unredacted store read as a redacted
  ## one.
  result = ExportManifest(present: false, ok: false, detail: "", format: "",
    policy: rpNone, policyText: "", categories: {}, cellsRewritten: 0,
    sourceDigest: "")
  if not sqliteToolAvailable():
    result.detail = sqliteLibraryReport()
    return
  if not fileExists(path):
    result.detail = "no such database: " & path
    return

  var detail = ""
  let present = linesOf(path, "select count(*) from sqlite_master where " &
    "type = 'table' and name = " & encodeText(exportManifestTable) & ";",
    detail)
  if detail.len > 0 or present.len != 1:
    result.detail = if detail.len > 0: detail else: "unreadable database"
    return
  if present[0].strip() != "1":
    result.detail = "this store carries no export manifest"
    return
  result.present = true

  let rows = linesOf(path, "select hex(key) || '" & canonicalFieldSeparator &
    "' || hex(value) from " & exportManifestTable & ";", detail)
  if detail.len > 0:
    result.detail = detail
    return

  var sawFormat = false
  var sawPolicy = false
  var sawCategories = false
  for line in rows:
    let parts = line.split(canonicalFieldSeparator)
    if parts.len != 2:
      result.detail = "unreadable manifest row"
      return
    let key = parseHexStr(parts[0])
    let value = parseHexStr(parts[1])
    case key
    of "format":
      result.format = value
      sawFormat = true
    of "policy":
      result.policyText = value
      sawPolicy = true
      let parsed = parseRedactionPolicy(value)
      if parsed.isSome:
        result.policy = parsed.get
      else:
        result.detail = "unknown redaction policy: " & value
        return
    of "policy.categories":
      sawCategories = true
      for name in value.split(','):
        if name.len == 0:
          continue
        var known = false
        for category in RedactionCategory:
          if $category == name:
            result.categories.incl(category)
            known = true
        if not known:
          result.detail = "unknown redaction category: " & name
          return
    of "source_digest":
      result.sourceDigest = value
    of "cells_rewritten":
      try:
        result.cellsRewritten = parseBiggestInt(value)
      except ValueError:
        result.detail = "unreadable cells_rewritten: " & value
        return
    else:
      if key.startsWith("redacted."):
        let name = key["redacted.".len .. ^1]
        for category in RedactionCategory:
          if $category == name:
            try:
              result.counts[category] = parseBiggestInt(value)
            except ValueError:
              result.detail = "unreadable count for " & name
              return

  if not sawFormat or not sawPolicy or not sawCategories:
    result.detail = "manifest is missing a required key"
    return
  if result.format != exportManifestFormat:
    result.detail = "unknown manifest format: " & result.format
    return
  result.ok = true
