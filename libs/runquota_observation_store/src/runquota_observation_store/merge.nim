## Merge: the append-only union of two observation stores.
##
## Merging local stores into a company-wide knowledge base must be
## idempotent and order-independent. It is also the fourth and last limb
## of the opaque-extensions rule — RunQuota manages extension
## registration, migration, retention cascade and MERGE — the three others
## having landed with the extension mechanism.
##
## Every row is an immutable fact about a completed event, so the
## merge is a join-semilattice over sets of rows and has NO conflict
## resolution: two facts with the same key are the same fact. That is what
## makes ``insert or ignore`` the whole algorithm rather than a shortcut,
## and it is also the assumption the algorithm rests on — a source that
## carried a DIFFERENT row under a key the destination already holds would
## be a source that had violated immutability upstream, and this module
## keeps the destination's copy rather than inventing a resolution rule for
## a case the store's own trigger forbids.
##
## FOUR RULES SHAPE EVERYTHING BELOW.
##
## * **A merge writes nothing that depends on WHEN it ran.** This is the
##   rule with teeth, and it is the one a first implementation gets wrong:
##   the obvious ``carried_at`` column on a carried row is enough to make
##   "two sources in either order" produce two different databases, because
##   the row carried first is stamped earlier in one order and later in the
##   other. There is no clock in this file. Order-independence is not a
##   property one asserts about a merge; it is a property one refrains from
##   destroying.
## * **Extension rows the receiver does not know are CARRIED, never
##   dropped.** "Does not know" is two cases and both are here: an
##   ``extension_id`` with no registry row at all, and a registered one
##   whose ``schema_version`` in the source is NEWER than the receiver
##   carries. The second is the dangerous one — the columns line up well
##   enough that a merge could insert the subset it recognises and lose the
##   rest silently, leaving a row that reads afterwards as a complete
##   observation of an older schema. That is precisely the "quietly lossy"
##   failure the specification names.
## * **Carried rows are UNQUERYABLE, structurally.** They land in a spine
##   table whose ``queryable`` column carries a check constraint pinning it
##   to zero, so no row anywhere can claim otherwise — not even one written
##   by a client reaching past this library into ``sqlite3``. There is no
##   read path from ``readExtensionColumns`` or from ``query.nim`` into
##   that table.
## * **A merge without the host and hardware dimension is REFUSED**, before
##   anything is written. Statistics must be hardware-qualified: durations pooled across unknown hardware
##   are not a weaker statistic, they are a misleading one. The check is on
##   the SOURCE, because the destination's dimension is its own business
##   and the rows arriving are the ones that would be unqualifiable.
##
## No daemon is involved on either side. The destination is a file this
## process opened and the source is a file it reads; ``runquotad`` is the
## only sanctioned reader of a LIVE store, and a merge is an offline
## operation over stores nobody is serving.
##
## OWNERS MERGE AS A LATTICE TOO, and a collision is REFUSED (schema
## version 6). A ``users`` row is keyed by ``owner_uid``, which is derived
## deterministically from the principal -- the uid, or the SID's hash -- so
## the same account seen on two hosts arrives under the same key with the
## same principal and collapses to one row. Its mutable columns combine by
## rules that do not depend on arrival order: ``first_seen`` takes the
## minimum, and the name is the greatest under one total order -- a name
## over no name, a readable name over a redaction token, then the later
## ``name_updated_at``, then the text itself as a tie-break. A key that
## arrives with a DIFFERENT principal is two accounts whose ids collided,
## and merging them would hand one user the other's rows; the merge is
## refused before anything is written, naming both principals.
##
## A SOURCE OLDER THAN THIS BUILD IS MIGRATED ON A PRIVATE COPY, never in
## place. The copy is taken with ``vacuum into`` (a read transaction on the
## source), opened -- which runs the forward-only ladder, including the
## version-6 backfill that gives every owner a ``users`` row -- merged from,
## and deleted. The source file is not written; a merge that migrated it in
## place would have changed a file the caller only asked to read.
##
## IDENTITY ROWS ARE IMMUTABLE FACTS UNDER CONTENT ADDRESSES (schema 12,
## "The identity chain" in ``docs/database.md``), so they too join by
## insert-or-ignore, with three rules that keep a source from planting a
## row that later causes refusals:
##
## * Every incoming identity row's id is RECOMPUTED from its content, and a
##   row whose id does not match refuses the merge before anything is
##   written. SQLite has no SHA-256, so the rows are read into this
##   process and hashed once each: a cost linear in the source's distinct
##   identities, not in its executions.
## * A row holding a redaction token anywhere in its content (a ``default``
##   export keeps ids and redacts content) is WHOLLY WEAKER than one holding
##   none: it is never hashed, never compared, and never the reason a merge
##   is refused. A token-free row arriving for an id held only as a token
##   row replaces it -- the only change an identity row ever undergoes,
##   and only ever toward real content, so it does not depend on order.
##   Equal ids with different token-free content are a hash collision and
##   refuse the merge, naming both, as owners do.
## * A ``strict`` export is never merged: its ids are keyed hashes
##   (``hmac:``) that join within the export and nowhere else, so its
##   executions would keep whichever task arrived first. A source whose
##   manifest names ``strict``, or that holds any ``hmac:`` id, is refused.
##
## ``host_hardware.first_seen_at`` and ``hosts.created_at`` combine as the
## earlier of the two. ``hosts.last_boot_id`` is the receiving daemon's
## runtime state: never overwritten, and a host new to the receiver gets
## ``''`` (unknown).
##
## The registry itself is NOT merged. Copying a source's registry row for
## an extension the receiver does not know would make the receiver claim to
## know it, which is exactly the claim the carried-row quarantine exists to
## avoid making.

import std/[algorithm, options, os, strutils, tables, times]

import runquota_core/identity_ids
import runquota_core/owner_id

import ./aggregate_fold, ./canonical, ./extensions, ./hardware, ./redaction,
  ./schema, ./sqlite_cli, ./store, ./types

type
  MergeOutcome* = enum
    moMerged = "merged"
    moUnavailable = "unavailable"
    moSourceUnreadable = "source-unreadable"
    moRefusedNewerSchema = "refused-newer-schema"
    moRefusedNoHostDimension = "refused-no-host-dimension"
    moRefusedIdentities = "refused-identities"
      ## An identity row whose id does not match its content, two stores
      ## holding different content under one id, or a ``strict`` export
      ## (``hmac:`` ids), which joins nowhere outside itself.
    moRefusedOwners = "refused-owners"
      ## An owner the two stores disagree about: the same ``owner_uid``
      ## derived from two different principals (a hash collision), or a
      ## source execution naming an owner with no ``users`` row.
    moRefusedLadderConflict = "refused-ladder-conflict"
      ## An extension both registries recorded a ladder for, whose ladders
      ## differ over the versions both cover: one id and version name one
      ## schema, so the two tables hold different products' facts.
    moFailed = "failed"

  MergeReport* = object
    outcome*: MergeOutcome
    detail*: string
    usersAdded*: int64
    hostsAdded*: int64
    hardwareIdentitiesAdded*: int64
    hostHardwareAdded*: int64
    repositoriesAdded*: int64
    tasksAdded*: int64
    projectsAdded*: int64
    runsAdded*: int64
    runEndsAdded*: int64
      ## ``run_ends`` rows (schema 10). A run's end record travels with the
      ## run, or the merged run would read as whatever its registration row
      ## said, which is ``complete`` for every daemon-backed run.
    executionsAdded*: int64
    cpuProfilesAdded*: int64
    memoryProfilesAdded*: int64
    ambientSamplesAdded*: int64
    extensionRowsAdded*: int64
    carriedRowsAdded*: int64
    knownExtensions*: seq[string]
      ## Source extensions the receiver knows at a version it can store, so
      ## their rows went into the real table and stayed queryable.
    carriedExtensions*: seq[string]
      ## Source extensions the receiver does not know, or knows only at an
      ## older version. Their rows are in quarantine.

const
  mergedSpineTables* = [
    "hosts", "hardware_identities", "host_hardware", "repositories", "tasks",
    "projects", "runs", runEndsTable, "executions",
    "execution_cpu_profiles", "execution_memory_profiles", "ambient_samples"]
    ## In foreign-key order, parents first. ``extension_registry`` is
    ## absent by decision, not by omission — see the module comment.

proc scalarOf(path, sql: string): int64 =
  let outcome = runSqlite(path, sql)
  if not outcome.ok:
    return -1
  try:
    parseBiggestInt(outcome.output.strip())
  except ValueError:
    -1

proc linesOf(path, sql: string): seq[string] =
  let outcome = runSqlite(path, sql)
  if not outcome.ok:
    return @[]
  for line in outcome.output.splitLines():
    if line.len > 0:
      result.add(line)

proc columnsOfTables(path: string; names: openArray[string]):
    Table[string, seq[string]] =
  ## Read just this merge's tables in one SQLite process. Hex preserves
  ## opaque column names, including separators and newlines.
  var requested: seq[string] = @[]
  for name in names:
    requested.add(encodeText(name))
  result = initTable[string, seq[string]]()
  if requested.len == 0:
    return
  for line in linesOf(path,
      "select hex(m.name) || '|' || hex(i.name) from sqlite_master m, " &
      "pragma_table_info(m.name) i where m.type = 'table' and m.name in (" &
      requested.join(", ") & ") order by m.name, i.cid;"):
    let parts = line.split('|')
    if parts.len != 2:
      return initTable[string, seq[string]]()
    try:
      result.mgetOrPut(parseHexStr(parts[0]), @[]).add(parseHexStr(parts[1]))
    except ValueError:
      return initTable[string, seq[string]]()

proc mergeCounts(path: string): seq[int64] =
  ## One process and one read snapshot for users, the spine and quarantine.
  var expressions: seq[string] = @[]
  for table in @["users"] & @mergedSpineTables & @[carriedExtensionTable]:
    expressions.add("(select count(*) from " & quoteIdentifier(table) & ")")
  let outcome = runSqlite(path, "select " & expressions.join(", ") & ";")
  if not outcome.ok:
    return @[]
  let parts = outcome.output.strip().split('|')
  if parts.len != expressions.len:
    return @[]
  for part in parts:
    try:
      result.add(parseBiggestInt(part))
    except ValueError:
      return @[]

proc sharedColumns(destination, source: seq[string]): seq[string] =
  ## The columns both sides have, in the DESTINATION's order. A source
  ## written by an older RunQuota is missing the columns later migrations
  ## added; those take their declared defaults, exactly as they do for an
  ## older client of an extension.
  for column in destination:
    if column in source:
      result.add(column)

proc hostDimensionDetail*(sourcePath: string): string =
  ## Empty means the source carries the host and hardware dimension.
  ## Anything else is the reason it does not, and is the text of the
  ## refusal.
  ##
  ## Three distinct failures, because they are three distinct ways to lose
  ## the hardware qualification and a reader of the refusal needs to know which one happened.
  let sourceTables = linesOf(sourcePath,
    "select name from sqlite_master where type = 'table';")
  for table in mergedSpineTables:
    if table notin sourceTables:
      return "source has no " & table & " table"

  let danglingHosts = scalarOf(sourcePath,
    "select (select count(*) from executions where host_id not in " &
    "(select host_id from hosts)) + (select count(*) from runs where " &
    "host_id not in (select host_id from hosts)) + (select count(*) from " &
    "host_hardware where host_id not in (select host_id from hosts)) + " &
    "(select count(*) from ambient_samples where host_id not in " &
    "(select host_id from hosts));")
  if danglingHosts < 0:
    return "source could not be read"
  if danglingHosts > 0:
    return $danglingHosts & " source row(s) name a host with no hosts row"

  let unqualified = scalarOf(sourcePath,
    "select count(*) from executions where hardware_id is null;")
  if unqualified < 0:
    return "source could not be read"
  if unqualified > 0:
    return $unqualified & " source execution(s) carry no hardware profile"

  let danglingProfiles = scalarOf(sourcePath,
    "select count(*) from executions e where not exists (select 1 from " &
    "host_hardware p where p.host_id = e.host_id and p.hardware_id = " &
    "e.hardware_id);")
  if danglingProfiles < 0:
    return "source could not be read"
  if danglingProfiles > 0:
    return $danglingProfiles &
      " source execution(s) name a hardware profile that is not there"
  ""

proc ownerDetail*(destinationPath, sourcePath: string): string =
  ## Empty means the source's owners can be merged into the destination's.
  ## Anything else is the text of the refusal.
  ##
  ## Two failures. A COLLISION -- one ``owner_uid``, two principals -- is
  ## refused because the alternative is two users sharing a scope; the
  ## ``users_principal_is_immutable`` trigger would abort the transaction
  ## anyway, but a refusal that names both principals is what an operator
  ## can act on. An UNOWNED EXECUTION -- a source row whose ``owner_uid``
  ## has no ``users`` row on either side -- is refused because the
  ## destination's schema refuses it, and a merge that got halfway before
  ## finding out would be worse than one that did not start.
  let attach = "attach database " & encodeText(sourcePath) & " as src;\n"
  # Every owner id whose two sides differ, decided below. A REDACTED
  # PRINCIPAL (a `default` export's token for a SID) is the weaker side, in
  # either order, but only once it is PROVEN to stand for the real
  # principal it meets: the token is the deterministic
  # `redactionToken(rcOwnerPrincipal, sid)`, and the owner id is
  # `ownerIdFromSid(sid)`, so both are recomputed here. A token that does
  # not match, two different tokens, a token for a kind other than `sid`,
  # and two real, different principals are all collisions.
  let differing = linesOf(destinationPath, attach &
    "select m.owner_uid || '|' || m.principal_kind || '|' || " &
    "hex(m.principal) || '|' || s.principal_kind || '|' || " &
    "hex(s.principal) from main.users m join src.users s on " &
    "s.owner_uid = m.owner_uid where m.principal_kind is not " &
    "s.principal_kind or m.principal is not s.principal " &
    "order by m.owner_uid;")
  var collisions: seq[string] = @[]
  for line in differing:
    let f = line.split('|')
    if f.len != 5:
      return "source owners could not be read"
    let ownerUid = (try: parseBiggestInt(f[0]) except ValueError: -1'i64)
    let here = parseHexStr(f[2])
    let there = parseHexStr(f[4])
    let describe = $ownerUid & ": " & f[1] & " " & here & " here, " & f[3] &
      " " & there & " in the source"
    if f[1] != f[3] or f[1] != "sid":
      collisions.add(describe)
      continue
    let hereToken = here.startsWith(redactionTokenPrefix)
    let thereToken = there.startsWith(redactionTokenPrefix)
    if hereToken == thereToken:
      # Two real principals, or two tokens: they differ, so they stand for
      # different SIDs (a token is deterministic in its SID).
      collisions.add(describe)
      continue
    let (token, real) = if hereToken: (here, there) else: (there, here)
    if redactionToken(rcOwnerPrincipal, real) != token or
        ownerIdFromSid(real) != ownerUid:
      collisions.add(describe)
  if collisions.len > 0:
    return "owner id collision: " & $collisions.len &
      " owner_uid value(s) name a different principal in each store (" &
      collisions.join("; ") & "); merging would give one account the " &
      "other's rows"
  let unowned = scalarOf(destinationPath, attach &
    "select count(*) from src.executions e where e.owner_uid is not null " &
    "and not exists (select 1 from src.users u where u.owner_uid = " &
    "e.owner_uid) and not exists (select 1 from main.users u where " &
    "u.owner_uid = e.owner_uid);")
  if unowned < 0:
    return "source owners could not be read"
  if unowned > 0:
    return $unowned & " source execution(s) name an owner with no users row"
  ""

proc ladderConflictDetail*(destinationPath, sourcePath: string): string =
  ## Empty means no extension's recorded ladder differs between the two
  ## stores. Anything else is the text of the refusal, naming each such
  ## extension with both stores' versions and digests.
  ##
  ## Each registry keeps the ladder up to its own version, so the two are
  ## compared on the steps both cover: a store at version 2 and one at 3 of
  ## the same ladder agree, and an extension only one store recorded a
  ## ladder for (registered while ladders were SQL text) conflicts with
  ## nothing. A recorded ladder that does not decode is reported, never
  ## read as agreeing.
  ##
  ## THE LADDERS ARE COMPARED, NEVER THE STORED DIGESTS. A source is a file
  ## from elsewhere: its digest column could be copied from the
  ## destination's beside another ladder, or be NULL beside a ladder (a
  ## CHECK is not re-verified by ``quick_check``). The digests named in a
  ## refusal are recomputed here from the bytes compared.
  let attach = "attach database " & encodeText(sourcePath) & " as src;\n"
  let outcome = runSqlite(destinationPath, attach &
    "select m.extension_id || '|' || m.schema_version || '|' || " &
    "hex(m.ladder) || '|' || s.schema_version || '|' || hex(s.ladder) " &
    "from main.extension_registry m join src.extension_registry s on " &
    "s.extension_id = m.extension_id where m.ladder is not null and " &
    "s.ladder is not null and cast(m.ladder as blob) <> " &
    "cast(s.ladder as blob) order by m.extension_id;")
  if not outcome.ok:
    return "extension registries could not be read: " &
      outcome.error.strip()
  var conflicts: seq[string] = @[]
  for line in outcome.output.splitLines():
    if line.len == 0:
      continue
    let fields = line.split('|')
    if fields.len != 5:
      return "extension registries could not be read"
    var hereBytes, thereBytes: string
    try:
      hereBytes = parseHexStr(fields[2])
      thereBytes = parseHexStr(fields[4])
    except ValueError:
      return "extension registries could not be read"
    var here, there: seq[LadderStep]
    var agree = false
    if decodeLadder(hereBytes, here) and decodeLadder(thereBytes, there):
      let shared = min(here.len, there.len)
      agree = encodeLadder(here[0 ..< shared]) ==
        encodeLadder(there[0 ..< shared])
    if not agree:
      conflicts.add(fields[0] & ": version " & fields[1] & " " &
        ladderDigest(hereBytes) & " here, version " & fields[3] & " " &
        ladderDigest(thereBytes) & " in the source")
  if conflicts.len > 0:
    return $conflicts.len & " extension(s) declared with another ladder in " &
      "each store (" & conflicts.join("; ") & "); one id and version name " &
      "one schema"
  ""

proc nameRank(table: string): string =
  ## The total order a merged name is chosen by, as a SQL row value over
  ## ``table``'s columns: some name before none, a readable name before a
  ## redaction token, a later update before an earlier one, then the text.
  ## A maximum under a total order is what makes the choice independent of
  ## which store arrived first.
  "(" & table & ".name is not null, substr(coalesce(" & table &
    ".name, ''), 1, 10) <> '[redacted:', coalesce(" & table &
    ".name_updated_at_unix_millis, -1), coalesce(" & table & ".name, ''))"

proc usersMergeStatement(): string =
  ## Source owners into the destination, combined by the lattice rules in
  ## the module header. ``principal`` is SET, not skipped, so that a
  ## collision ``ownerDetail`` failed to catch still meets the immutability
  ## trigger and aborts the transaction rather than merging silently.
  let wins = nameRank("excluded") & " > " & nameRank("users")
  "insert into main.users (owner_uid, principal_kind, principal, name, " &
    "first_seen_at_unix_millis, name_updated_at_unix_millis) select " &
    "owner_uid, principal_kind, principal, name, " &
    "first_seen_at_unix_millis, name_updated_at_unix_millis from " &
    "src.users where true on conflict (owner_uid) do update set " &
    "principal_kind = excluded.principal_kind, " &
    # The real principal wins over a token, whichever side brought it, so
      # the result does not depend on the order of the merges. Two real
      # principals that differ never get here (`ownerDetail` refused them),
      # and if one did, setting it would meet the immutability trigger.
    "principal = case when substr(users.principal, 1, " &
    $redactionTokenPrefix.len & ") = " & encodeText(redactionTokenPrefix) &
    " and substr(excluded.principal, 1, " & $redactionTokenPrefix.len &
    ") <> " & encodeText(redactionTokenPrefix) &
    " then excluded.principal else users.principal end, " &
    "first_seen_at_unix_millis = min(users.first_seen_at_unix_millis, " &
    "excluded.first_seen_at_unix_millis), " &
    "name = case when " & wins & " then excluded.name else users.name end, " &
    "name_updated_at_unix_millis = case when " & wins &
    " then excluded.name_updated_at_unix_millis else " &
    "users.name_updated_at_unix_millis end;\n"

type IdentityTable = object
  ## One identity table: its key, its content columns, and which of them
  ## are text (the only cells a redaction token can be in).
  name: string
  key: string
  content: seq[string]
  text: seq[string]

const hardwareTextColumns = ["cpu_model", "disk_class", "fs_type", "arch",
  "os", "os_version", "kernel_version", "virtualization", "cpu_share_group"]

proc identityTables(): seq[IdentityTable] =
  @[IdentityTable(name: "hardware_identities", key: "hardware_id",
      content: @["cpu_model", "physical_cores", "logical_cores", "ram_bytes",
        "swap_bytes", "disk_class", "fs_type", "arch", "os", "os_version",
        "kernel_version", "virtualization", "cpu_share_group"],
      text: @hardwareTextColumns),
    IdentityTable(name: "repositories", key: "repository_id",
      content: @["canonical_remote"], text: @["canonical_remote"]),
    IdentityTable(name: "tasks", key: "task_id",
      content: @["repository_id", "kind", "name"], text: @["kind", "name"]),
    IdentityTable(name: "projects", key: "project_id",
      content: @["name"], text: @["name"])]

proc tokenExpression(alias: string; columns: openArray[string]): string =
  ## True when any of ``columns`` holds a redaction token, anywhere in it.
  var parts: seq[string] = @[]
  for column in columns:
    parts.add("instr(coalesce(" & alias & "." & column & ", ''), " &
      encodeText(redactionTokenPrefix) & ") > 0")
  "(" & parts.join(" or ") & ")"

proc hasToken(value: string): bool =
  redactionTokenPrefix in value

proc recomputedId(table: string; fields: seq[string]): string =
  ## The content address of one identity row from its content columns, in
  ## ``identityTables`` order. Empty when the content cannot be read as
  ## that table's (which refuses the merge like a mismatch).
  try:
    case table
    of "hardware_identities":
      profileHash(HardwareProfile(cpuModel: fields[0],
        physicalCores: parseBiggestInt(fields[1]),
        logicalCores: parseBiggestInt(fields[2]),
        ramBytes: parseBiggestInt(fields[3]),
        swapBytes: parseBiggestInt(fields[4]),
        diskClass: parseEnum[DiskClass](fields[5]), fsType: fields[6],
        arch: fields[7], os: fields[8], osVersion: fields[9],
        kernelVersion: fields[10], virtualization: fields[11],
        cpuShareGroup: fields[12]))
    of "repositories":
      if isCanonicalRemote(fields[0]): repositoryId(fields[0]) else: ""
    of "tasks":
      taskId(fields[0], fields[1], fields[2])
    of "projects":
      projectId(fields[0])
    else: ""
  except ValueError:
    ""

proc identityDetail*(destinationPath, sourcePath: string): string =
  ## Empty means the source's identity rows can be merged. Anything else is
  ## the text of the refusal; see the module header for the three rules.
  let manifest = readExportManifest(sourcePath)
  if manifest.ok and manifest.policy == rpStrict:
    return "the source is a strict export: its ids are keyed hashes that " &
      "join within the export and nowhere else"
  # The prefix is matched without case: a source that wrote `HMAC:` is
  # still a keyed export, never a content address.
  proc keyed(column: string): string =
    "lower(substr(" & column & ", 1, 5)) = 'hmac:'"
  let hmacIds = scalarOf(sourcePath,
    "select (select count(*) from repositories where " &
    keyed("repository_id") & ") + (select count(*) from tasks where " &
    keyed("task_id") & " or " & keyed("repository_id") & ") + " &
    "(select count(*) from projects where " & keyed("project_id") & ") + " &
    "(select count(*) from executions where " & keyed("task_id") & ") + " &
    "(select count(*) from runs where " & keyed("project_id") & ");")
  if hmacIds < 0:
    return "source identities could not be read"
  if hmacIds > 0:
    return $hmacIds & " source row(s) hold keyed (hmac:) ids, which only a " &
      "strict export writes"
  var mismatched: seq[string] = @[]
  for table in identityTables():
    var columns = @["hex(" & table.key & ")"]
    for column in table.content:
      columns.add("'x' || hex(cast(" & column & " as blob))")
    let outcome = runSqlite(sourcePath, "select " & columns.join(
        " || '|' || ") &
      " from " & table.name & ";")
    if not outcome.ok:
      return "source identities could not be read"
    for line in outcome.output.splitLines():
      if line.len == 0:
        continue
      let parts = line.split('|')
      if parts.len != table.content.len + 1:
        return "source identities could not be read"
      var fields: seq[string] = @[]
      var token = false
      try:
        for part in parts[1 .. ^1]:
          fields.add(parseHexStr(part[1 .. ^1]))
          if hasToken(fields[^1]):
            token = true
        let id = parseHexStr(parts[0])
        if token:
          # A redacted row is never hashed (its content is gone), but its
          # id must still have the shape of one: otherwise a crafted source
          # plants a row under any string at all.
          if not isIdentityId(id):
            mismatched.add(table.name & " " & id)
          continue
        if recomputedId(table.name, fields) != id:
          mismatched.add(table.name & " " & id)
      except ValueError:
        return "source identities could not be read"
  if mismatched.len > 0:
    return $mismatched.len & " source identity row(s) do not match their " &
      "content: " & mismatched[0 ..< min(5, mismatched.len)].join("; ")
  let attach = "attach database " & encodeText(sourcePath) & " as src;\n"
  for table in identityTables():
    var differs: seq[string] = @[]
    for column in table.content:
      differs.add("m." & column & " is not s." & column)
    let collisions = linesOf(destinationPath, attach &
      "select m." & table.key & " from main." & table.name & " m join src." &
      table.name & " s on s." & table.key & " = m." & table.key & " where (" &
      differs.join(" or ") & ") and not " & tokenExpression("m", table.text) &
      " and not " & tokenExpression("s", table.text) & " order by 1;")
    if collisions.len > 0:
      return "identity collision: " & $collisions.len & " " & table.name &
        " id(s) name different content in each store (" &
        collisions[0 ..< min(5, collisions.len)].join("; ") & ")"
  ""

proc identityMergeStatement(table: IdentityTable): string =
  ## Source identity rows into the destination: insert-or-ignore, except
  ## that a token-free row replaces one held only with redaction tokens.
  var assignments: seq[string] = @[]
  for column in table.content:
    assignments.add(column & " = excluded." & column)
  let columns = @[table.key] & table.content
  "insert into main." & table.name & " (" & columns.join(", ") & ") select " &
    columns.join(", ") & " from src." & table.name & " where true " &
    "on conflict (" & table.key & ") do update set " &
    assignments.join(", ") & " where " &
    tokenExpression(table.name, table.text) & " and not " &
    tokenExpression("excluded", table.text) & ";\n"

proc hostsMergeStatement(): string =
  ## ``created_at`` the earlier of the two; ``last_boot_id`` never taken
  ## from a source, and empty (unknown) on a host new to the receiver.
  "insert into main.hosts (host_id, created_at_unix_millis, last_boot_id) " &
    "select host_id, created_at_unix_millis, '' from src.hosts where true " &
    "on conflict (host_id) do update set created_at_unix_millis = " &
    "min(hosts.created_at_unix_millis, excluded.created_at_unix_millis);\n"

proc hostHardwareMergeStatement(): string =
  ## A pair seen by both stores keeps the earlier ``first_seen_at``.
  "insert into main.host_hardware (host_id, hardware_id, " &
    "first_seen_at_unix_millis) select host_id, hardware_id, " &
    "first_seen_at_unix_millis from src.host_hardware where true " &
    "on conflict (host_id, hardware_id) do update set " &
    "first_seen_at_unix_millis = min(host_hardware.first_seen_at_unix_millis, " &
    "excluded.first_seen_at_unix_millis);\n"

proc sourceExtensionTables*(sourcePath: string): seq[string] =
  ## Every extension table the SOURCE holds, discovered from its schema
  ## rather than from its registry.
  ##
  ## The registry is the authority on what an extension IS; it is not the
  ## authority on what a file contains. A source whose registry row went
  ## missing still holds rows somebody's product wrote, and dropping them
  ## because a bookkeeping row was absent is the lossy behaviour this
  ## milestone exists to forbid. ``substr`` rather than ``like``: ``_`` is
  ## a LIKE wildcard, so ``like 'ext_%'`` would also match ``extra_...``.
  result = linesOf(sourcePath,
    "select name from sqlite_master where type = 'table' and substr(name, " &
    "1, " & $extensionTablePrefix.len & ") = " &
    encodeText(extensionTablePrefix) & " order by name;")
  result.sort()

proc sourceExtensionVersion(sourcePath, extensionId: string): int64 =
  ## What the SOURCE says its extension's schema version is. Zero when the
  ## source has no registry row for it — an unknown version is not version
  ## one, and a carried row records the number the source actually claimed.
  let value = scalarOf(sourcePath,
    "select coalesce((select schema_version from extension_registry where " &
    "extension_id = " & encodeText(extensionId) & "), 0);")
  if value < 0: 0 else: value

proc carriedPayloadExpression*(columns: openArray[string]): string =
  ## The opaque rendering of one source extension row.
  ##
  ## It is the same encoding ``canonical.nim`` uses, with the column NAME
  ## in front of each cell, so a carried row records what the source called
  ## its columns as well as what was in them — which is the difference
  ## between quarantining a row and quarantining a tuple nobody can ever
  ## interpret again. Every name here arrived from ``pragma_table_info`` on
  ## the source database; not one of them is written down in RunQuota.
  var parts: seq[string] = @[]
  for column in columns:
    parts.add(encodeText(column) & " || '=' || " &
      canonicalValueExpression(column))
  parts.join(" || '" & canonicalFieldSeparator & "' || ")

proc removeStoreFiles(path: string) =
  for suffix in ["", "-wal", "-shm", "-journal"]:
    try:
      removeFile(path & suffix)
    except CatchableError:
      discard

proc migratedSourceCopy(sourcePath, destinationPath: string):
    tuple[path, detail: string] =
  ## A private copy of ``sourcePath`` at this build's schema, beside the
  ## destination (the one directory a merge already writes to). Empty
  ## ``path`` with the reason in ``detail`` when it cannot be made.
  let copy = destinationPath & ".merge-source-" & $getCurrentProcessId() &
    "-" & $int64(epochTime() * 1000.0) & ".sqlite3"
  removeStoreFiles(copy)
  let snapshot = runSqlite(sourcePath, "vacuum into " & encodeText(copy) & ";")
  if not snapshot.ok:
    removeStoreFiles(copy)
    return ("", "could not copy the source: " & snapshot.error.strip())
  let migrated = openObservationStore(copy, createParent = false)
  if not migrated.captureEnabled:
    removeStoreFiles(copy)
    return ("", migrated.report)
  (copy, "")

proc mergeObservationStore*(destination: ObservationStore;
                            sourcePath: string): MergeReport =
  ## Unions ``sourcePath`` into ``destination``. Never raises.
  result = MergeReport(outcome: moFailed, detail: "", hostsAdded: 0,
    runsAdded: 0, executionsAdded: 0,
    ambientSamplesAdded: 0, extensionRowsAdded: 0, carriedRowsAdded: 0,
    knownExtensions: @[], carriedExtensions: @[])

  if not destination.captureEnabled:
    result.outcome = moUnavailable
    result.detail = "destination store is not open"
    return
  if not sqliteToolAvailable():
    result.outcome = moUnavailable
    result.detail = sqliteLibraryReport()
    return
  if not fileExists(sourcePath):
    result.outcome = moSourceUnreadable
    result.detail = "no such database: " & sourcePath
    return

  let integrity = runSqlite(sourcePath, "pragma quick_check;")
  if not integrity.ok or integrity.output.strip() != "ok":
    result.outcome = moSourceUnreadable
    result.detail = "source is not a readable database"
    return

  let sourceVersion = scalarOf(sourcePath, "pragma user_version;")
  if sourceVersion < 0:
    result.outcome = moSourceUnreadable
    result.detail = "source schema version is unreadable"
    return
  if sourceVersion > spineSchemaVersion:
    # The same refusal ``openObservationStore`` makes, for the same reason:
    # a schema this build does not understand cannot be read correctly, and
    # reading it anyway would silently drop whatever the newer version
    # added.
    result.outcome = moRefusedNewerSchema
    result.detail = "source is at schema " & $sourceVersion &
      ", this build understands at most " & $spineSchemaVersion
    return

  if sourceVersion < spineSchemaVersion:
    # AN OLDER SOURCE IS MIGRATED ON A COPY. See the module header.
    let copy = migratedSourceCopy(sourcePath, destination.path)
    if copy.path.len == 0:
      result.outcome = moSourceUnreadable
      result.detail = "source at schema " & $sourceVersion &
        " could not be migrated for merging: " & copy.detail
      return
    try:
      result = mergeObservationStore(destination, copy.path)
    finally:
      removeStoreFiles(copy.path)
    return

  let dimension = hostDimensionDetail(sourcePath)
  if dimension.len > 0:
    # REFUSED BEFORE ANYTHING IS WRITTEN. A partial merge that stopped on
    # the first unqualifiable row would have already pooled the rows before
    # it, and hardware qualification is about the aggregate rather than about the row.
    result.outcome = moRefusedNoHostDimension
    result.detail = dimension
    return

  let identities = identityDetail(destination.path, sourcePath)
  if identities.len > 0:
    # REFUSED BEFORE ANYTHING IS WRITTEN, like the host dimension above.
    result.outcome = moRefusedIdentities
    result.detail = identities
    return

  let owners = ownerDetail(destination.path, sourcePath)
  if owners.len > 0:
    # REFUSED BEFORE ANYTHING IS WRITTEN, like the host dimension above.
    result.outcome = moRefusedOwners
    result.detail = owners
    return

  let ladders = ladderConflictDetail(destination.path, sourcePath)
  if ladders.len > 0:
    # REFUSED BEFORE ANYTHING IS WRITTEN, like the host dimension above.
    result.outcome = moRefusedLadderConflict
    result.detail = ladders
    return

  let before = mergeCounts(destination.path)
  if before.len == 0:
    result.detail = "destination row counts could not be read"
    return
  var extensionTables: seq[string] = @[]
  for table in sourceExtensionTables(sourcePath):
    if isStorableIdentifier(table[extensionTablePrefix.len .. ^1]):
      extensionTables.add(table)
  let requestedTables = @mergedSpineTables & extensionTables
  let sourceColumnsByTable = columnsOfTables(sourcePath, requestedTables)
  let destinationColumnsByTable = columnsOfTables(destination.path,
                                                requestedTables)

  # ATTACH cannot run inside a transaction, so the batch is attach, one
  # transaction, detach. Everything that writes is inside the transaction:
  # a merge that failed halfway would otherwise leave the destination
  # holding executions whose extension rows never arrived.
  var sql = "attach database " & encodeText(sourcePath) & " as src;\n"
  sql.add("begin immediate;\n")
  # OWNERS FIRST: an execution naming an owner with no `users` row is
  # refused by the destination's schema.
  sql.add(usersMergeStatement())
  var identityByName = initTable[string, IdentityTable]()
  for table in identityTables():
    identityByName[table.name] = table
  for table in mergedSpineTables:
    case table
    of "hosts":
      sql.add(hostsMergeStatement())
      continue
    of "host_hardware":
      sql.add(hostHardwareMergeStatement())
      continue
    else:
      if identityByName.hasKey(table):
        sql.add(identityMergeStatement(identityByName[table]))
        continue
    let columns = sharedColumns(destinationColumnsByTable.getOrDefault(table),
                                sourceColumnsByTable.getOrDefault(table))
    if columns.len == 0:
      result.detail = "no shared columns in " & table
      return
    sql.add("insert or ignore into main." & table & " (" &
      columns.join(", ") & ") select " & columns.join(", ") & " from src." &
      table & ";\n")

  var extensionRowsBefore = 0'i64
  for table in extensionTables:
    let extensionId = table[extensionTablePrefix.len .. ^1]
    let sourceColumns = sourceColumnsByTable.getOrDefault(table)
    let runKeyed = keyExecutionColumn notin sourceColumns and
      keyHostColumn in sourceColumns and keyRunColumn in sourceColumns and
      keyRowIndexColumn in sourceColumns
    if keyHostColumn notin sourceColumns or
        (keyExecutionColumn notin sourceColumns and not runKeyed):
      # Not joinable to the spine, so there is nothing to attach it to.
      # This is the shape the registration path already refuses.
      continue
    let version = sourceExtensionVersion(sourcePath, extensionId)
    let known = destination.extensionRegistryEntry(extensionId)
    let receiverKnows = known.isSome and known.get.schemaVersion >= version and
      destination.extensionTableExists(table) and
      known.get.isRunKeyed == runKeyed
    if runKeyed and not receiverKnows:
      # A RUN-KEYED TABLE THIS STORE CANNOT HOLD IS REFUSED, NOT DROPPED:
      # the quarantine is keyed by execution and has nowhere to carry a
      # run's rows, and a merge never drops a row. Nothing has been
      # written yet.
      result.outcome = moFailed
      result.detail = "the source holds run-keyed extension " & extensionId &
        " at schema version " & $version & ", which this store does not " &
        "have; declare it here first"
      return
    if receiverKnows:
      let columns = sharedColumns(destinationColumnsByTable.getOrDefault(table),
                                  sourceColumns)
      if columns.len == 0:
        continue
      extensionRowsBefore += scalarOf(destination.path,
        "select count(*) from " & table & ";")
      sql.add("insert or ignore into main." & table & " (" &
        columns.join(", ") & ") select " & columns.join(", ") &
        " from src." & table & ";\n")
      result.knownExtensions.add(extensionId)
    else:
      sql.add("insert or ignore into main." & carriedExtensionTable &
        " (extension_id, schema_version, " & keyHostColumn & ", " &
        keyExecutionColumn & ", payload, queryable) select " &
        encodeText(extensionId) & ", " & encodeInt(version) & ", " &
        keyHostColumn & ", " & keyExecutionColumn & ", " &
        carriedPayloadExpression(sourceColumns) & ", 0 from src." & table &
        ";\n")
      result.carriedExtensions.add(extensionId)
  sql.add("commit;\ndetach database src;\n")

  let merged = destination.runStatement(sql)
  # Rows that did not come through the observation writer: the published
  # aggregate's folds may no longer cover the store (``aggregate_fold``),
  # so they are read again. After the attempt whatever it answered (the
  # script is `commit; detach`, so a failure can follow a commit), and
  # before the counts below, which may also fail after the commit.
  discardAggregateFolds()
  if not merged:
    result.outcome = moFailed
    result.detail = destination.lastError
    return

  let after = mergeCounts(destination.path)
  if after.len == 0:
    result.detail = "merge committed, but destination row counts could not be read"
    return
  result.usersAdded = after[0] - before[0]
  for i, table in mergedSpineTables:
    let added = after[i + 1] - before[i + 1]
    case table
    of "hosts": result.hostsAdded = added
    of "hardware_identities": result.hardwareIdentitiesAdded = added
    of "host_hardware": result.hostHardwareAdded = added
    of "repositories": result.repositoriesAdded = added
    of "tasks": result.tasksAdded = added
    of "projects": result.projectsAdded = added
    of "runs": result.runsAdded = added
    of runEndsTable: result.runEndsAdded = added
    of "executions": result.executionsAdded = added
    of "execution_cpu_profiles": result.cpuProfilesAdded = added
    of "execution_memory_profiles": result.memoryProfilesAdded = added
    of "ambient_samples": result.ambientSamplesAdded = added
    else: discard
  result.carriedRowsAdded = after[^1] - before[^1]
  var extensionRowsAfter = 0'i64
  for extensionId in result.knownExtensions:
    extensionRowsAfter += scalarOf(destination.path,
      "select count(*) from " & extensionTableName(extensionId) & ";")
  result.extensionRowsAdded = extensionRowsAfter - extensionRowsBefore
  result.outcome = moMerged

proc mergeObservationStores*(destinationPath, sourcePath: string): MergeReport =
  ## The same merge, against a destination this call opens itself.
  ##
  ## Merging must be possible with NO LIVE DAEMON on either side, and this
  ## is the entry point that says so in its signature: two paths, no
  ## socket, no rendezvous directory, no lease authority.
  let destination = openObservationStore(destinationPath)
  if not destination.captureEnabled:
    return MergeReport(outcome: moUnavailable, detail: destination.report,
      knownExtensions: @[], carriedExtensions: @[])
  mergeObservationStore(destination, sourcePath)

proc carriedExtensionRows*(store: ObservationStore;
    extensionId: string): seq[string] =
  ## The quarantined payloads for one extension, ordered by the spine key.
  ##
  ## THIS IS NOT A QUERY INTERFACE OVER THEM, and the distinction is the
  ## specification's: carried rows "MUST NOT be queried". What this returns
  ## is the opaque payload text, which is how an operator confirms the rows
  ## are THERE — the evidence that the merge was not lossy. Nothing here
  ## decodes a column, and no aggregate is computed over one.
  if not store.captureEnabled or not isStorableIdentifier(extensionId):
    return @[]
  for row in store.runQuery("select " & selectText("payload") & " from " &
      carriedExtensionTable & " where extension_id = " &
      encodeText(extensionId) & " order by " & keyHostColumn & ", " &
      keyExecutionColumn & ", schema_version;"):
    if row.len == 1:
      result.add(decodeText(row[0]))
