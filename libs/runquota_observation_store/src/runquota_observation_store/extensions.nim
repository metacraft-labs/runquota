## Domain extensions: product-owned tables joined to the execution spine.
##
## The rule: *RunQuota manages extension registration, migration,
## retention cascade and merge, and MUST NOT interpret extension columns.*
##
## Everything in this module is MECHANISM. Not one line of it knows what
## any extension column means, and that is not a matter of taste: an
## extension is owned by the product that declares it, so a daemon that
## read one of its columns would have taken a dependency on a schema
## nobody promised it.
##
## The boundary is kept honest structurally, not by review:
##
## * **The only table names here are composed**, from the prefix and the
##   caller's ``extension_id``. A concrete extension table name never
##   appears in RunQuota source, which is the naming rule the registry's
##   own check constraint already enforces (``schema.nim``).
## * **The only column names here are the two SPINE KEY columns** every
##   extension table is keyed on, plus the columns of the registry, which
##   is a spine table. The key is the JOIN TO THE SPINE and is not payload;
##   every payload column name this module ever puts into SQL arrives as a
##   parameter from the caller.
##
## ``tests/unit/t_observation_store_extension_boundary.nim`` asserts both,
## over a source set it discovers by walking rather than by listing, and
## with positive controls: a scanner that finds nothing anywhere agrees
## with every implementation.
##
## Two other rules shape the entry points below.
##
## * **Degrade, never fail.** Nothing here raises. Every refusal is
##   a returned value; a store that is not open answers "unavailable".
## * **A version that cannot be stored is REFUSED, never approximated.** A
##   client declaring a schema version this database has no route to would
##   otherwise get its rows written into the shape the table happens to
##   have, and the registry would then claim a version the table does not
##   carry. That is the extension-level form of the refusal the spine
##   already makes at ``openObservationStore``.

import std/[algorithm, options, strutils, tables]

import runquota_ladder

import ./aggregate_fold, ./ids, ./schema, ./sha256, ./sqlite_cli, ./store,
  ./types

export runquota_ladder

const
  extensionTablePrefix* = "ext_"
    ## The naming rule, in the one place it is composed. ``schema.nim``
    ## states the same rule as a check constraint on the registry, so a
    ## row naming a table any other way is unstorable.

  keyHostColumn* = "host_id"
  keyExecutionColumn* = "execution_id"
    ## The two columns an extension table MUST be keyed on, and the ONLY
    ## column names this module is allowed to write down. They are the
    ## join to the spine, not extension payload.
  keyRunColumn* = "run_id"
  keyRowIndexColumn* = "row_index"
    ## The key of a RUN-KEYED extension table after ``host_id``
    ## (``runquota_ladder.createRunTable``): its join to ``runs``, and the
    ## row's index within the run.

  maxIdentifierLength* = 64

  extensionShapeConstraint* = "rq_extension_shape"
    ## The name SQLite reports when an extension table fails the shape
    ## check. It is how a refused SHAPE is told apart from a migration step
    ## that failed to run at all.

type
  ExtensionDeclaration* = object
    ## What a client says about its own extension. ``steps[i]`` takes the
    ## extension's table from version ``i`` to version ``i + 1``, so
    ## ``steps[0]`` creates the table and the ladder is forward-only
    ## exactly as the spine's is.
    ##
    ## THE LADDER IS DATA, NEVER SQL (``runquota_ladder``).
    ## RunQuota composes every statement from it; a declaration cannot name
    ## another table, a trigger, a pragma or a file.
    ##
    ## The ladder is what makes a declared version STORABLE. A client that
    ## declares version N and carries fewer than N steps has named a
    ## version this database has no route to, and is refused.
    extensionId*: string
    owner*: string
    schemaVersion*: int64
    steps*: seq[LadderStep]

  ExtensionOutcome* = enum
    ## The result of declaring an extension. Four acceptances and the
    ## refusals, distinguished because "refused" and "accepted an older
    ## client" must never be told apart by their side effects alone.
    eoCreated = "created"
    eoUpToDate = "up-to-date"
    eoMigrated = "migrated"
    eoAcceptedOlder = "accepted-older"
    eoUnavailable = "unavailable"
    eoRefusedIdentifier = "refused-identifier"
    eoRefusedUnstorableVersion = "refused-unstorable-version"
    eoRefusedShape = "refused-shape"
    eoRefusedMigrationFailed = "refused-migration-failed"
    eoRefusedOwner = "refused-owner"
    eoRefusedFormat = "refused-format"
      ## The declaration's ladder breaks a rule of the data form, or it
      ## arrived as SQL text, which the daemon never runs.
    eoRefusedLadderConflict = "refused-ladder-conflict"
      ## The declaration's steps differ from the ladder the registry
      ## recorded for the versions both cover: one id and version name one
      ## schema, so a second ladder under them is another product's table.

  ExtensionWrite* = enum
    ## The result of writing one extension row.
    ewWritten = "written"
    ewUnavailable = "unavailable"
    ewNotRegistered = "not-registered"
    ewRefusedUnstorableVersion = "refused-unstorable-version"
    ewRefusedRow = "refused-row"
    ewRejected = "rejected"

  ExtensionValueKind* = enum
    evNull, evText, evInt, evReal

  ExtensionValue* = object
    ## One opaque cell. RunQuota knows the four SQL storage classes
    ## because it has to write a literal; it knows nothing about what the
    ## value means.
    case kind*: ExtensionValueKind
    of evNull: discard
    of evText: text*: string
    of evInt: number*: int64
    of evReal: real*: float64

  ExtensionRow* = object
    ## One row of an extension table: the spine key, and a payload the
    ## caller names.
    hostId*: string
    executionId*: string
    columns*: seq[string]
    values*: seq[ExtensionValue]

  RunExtensionRow* = object
    ## One row of a RUN-KEYED extension table: the run's key, the row's
    ## index within the run, and a payload the caller names.
    hostId*: string
    runId*: string
    rowIndex*: int64
    columns*: seq[string]
    values*: seq[ExtensionValue]

  DoomedKind* = enum
    dkStartedBefore = "started-before"
    dkBeyondNewest = "beyond-newest"

  DoomedExecutions* = object
    ## WHICH executions a pass is about, as a value.
    ##
    ## The extension mechanism had one shape and spelled it as an
    ## ``int64`` cutoff. Retention's row-count bound cannot be spelled that way at all: with N rows to
    ## keep, whether a given row is doomed depends on how many others there
    ## are, so there is no timestamp that expresses it. Making the doomed
    ## set a value keeps ONE cascade — the registry-driven one below — for
    ## both bounds, instead of a second copy of it that could drift.
    ##
    ## RunQuota composes every predicate here. A caller supplies a number,
    ## never a fragment of SQL.
    case kind*: DoomedKind
    of dkStartedBefore:
      cutoffUnixMillis*: int64
    of dkBeyondNewest:
      keepNewest*: int64

  PruneOutcome* = object
    ## What a retention pass removed. The extension figure is reported
    ## separately from the spine figure because "the cascade ran" and "the
    ## cascade removed anything" are different claims.
    pruned*: bool
    executionsRemoved*: int64
    extensionRowsRemoved*: int64
    carriedRowsRemoved*: int64
      ## Rows in the merge quarantine that went with their parent. Counted
      ## apart from ``extensionRowsRemoved`` because they are rows of a
      ## schema this database does not have, and pooling the two figures
      ## would report a cascade into tables that do not exist here.
    extensionsCascaded*: seq[string]
    detail*: string

proc extNull*(): ExtensionValue = ExtensionValue(kind: evNull)
proc extText*(value: string): ExtensionValue =
  ExtensionValue(kind: evText, text: value)
proc extInt*(value: int64): ExtensionValue =
  ExtensionValue(kind: evInt, number: value)
proc extReal*(value: float64): ExtensionValue =
  ExtensionValue(kind: evReal, real: value)

proc extensionTableName*(extensionId: string): string =
  ## The naming rule, composed. This is the only place in RunQuota where
  ## an extension table name comes into existence.
  extensionTablePrefix & extensionId

proc isStorableIdentifier*(name: string): bool =
  ## Whether ``name`` may be interpolated into SQL as an identifier.
  ##
  ## This is a check on the SHAPE of a name, not on its meaning: RunQuota
  ## builds these statements by concatenation, so a name that is not a
  ## bare lowercase identifier is refused rather than quoted. Refusing is
  ## the honest answer — a client that wants a column named with a space
  ## in it is asking RunQuota to make a decision about its schema.
  if name.len == 0 or name.len > maxIdentifierLength:
    return false
  if name[0] notin {'a' .. 'z'}:
    return false
  for c in name:
    if c notin {'a' .. 'z', '0' .. '9', '_'}:
      return false
  true

# ---------------------------------------------------------------------------
# Statement builders. Exported so that what RunQuota emits against an
# extension table can be inspected directly, rather than inferred from the
# source that builds it.
# ---------------------------------------------------------------------------

proc isRunKeyed*(row: ExtensionRegistryRow): bool =
  ## Whether the registered extension's table is keyed on the run. Only a
  ## data-form ladder can create one, so it is read from the recorded
  ## ladder; an extension with none is execution-keyed.
  ladderIsRunKeyed(row.ladder)

proc extensionKeyOf*(runKeyed: bool): seq[string] =
  ## The key columns of a table of this shape, in key order.
  if runKeyed: @[keyHostColumn, keyRunColumn, keyRowIndexColumn]
  else: @[keyHostColumn, keyExecutionColumn]

proc runExtensionShapeGate*(tableName: string): string =
  ## ``extensionShapeGate`` for a run-keyed table: keyed on the run's key
  ## and the row index, with a foreign key to ``runs``.
  let quoted = encodeText(tableName)
  "create temp table rq_extension_shape_gate (ok integer constraint " &
    extensionShapeConstraint & " check (ok = 1));\n" &
  "insert into rq_extension_shape_gate select case when (select count(*) " &
    "from pragma_table_info(" & quoted & ") where name in (" &
    encodeText(keyHostColumn) & ", " & encodeText(keyRunColumn) & ", " &
    encodeText(keyRowIndexColumn) & ") and pk > 0) = 3 then 1 else 0 end;\n" &
  "insert into rq_extension_shape_gate select case when (select " &
    "count(distinct id) from pragma_foreign_key_list(" & quoted &
    ") where \"table\" = 'runs') >= 1 then 1 else 0 end;\n"

proc extensionShapeGate*(tableName: string): string =
  ## SQL that ABORTS unless ``tableName`` has the shape the specification
  ## requires: keyed on the two spine key columns, with a foreign key to
  ## ``executions``.
  ##
  ## It is written as a constraint violation rather than as a query whose
  ## result is inspected afterwards, so that it can run INSIDE the same
  ## transaction as the ``create table`` it is checking. A shape check that
  ## ran after the commit would have to drop a table it had already
  ## published, and a reader between the two would see an extension table
  ## RunQuota had already decided was invalid.
  ##
  ## The constraint is NAMED, because the name is what tells a refused
  ## shape apart from a migration step that simply did not run: SQLite
  ## reports an unnamed check by its expression, and "CHECK constraint
  ## failed: ok = 1" says nothing about which of the two happened.
  let quoted = encodeText(tableName)
  "create temp table rq_extension_shape_gate (ok integer constraint " &
    extensionShapeConstraint & " check (ok = 1));\n" &
  "insert into rq_extension_shape_gate select case when (select count(*) " &
    "from pragma_table_info(" & quoted & ") where name in (" &
    encodeText(keyHostColumn) & ", " & encodeText(keyExecutionColumn) &
    ") and pk > 0) = 2 then 1 else 0 end;\n" &
  "insert into rq_extension_shape_gate select case when (select " &
    "count(distinct id) from pragma_foreign_key_list(" & quoted &
    ") where \"table\" = 'executions') >= 1 then 1 else 0 end;\n"

proc boundValue(value: ExtensionValue): SqlValue =
  case value.kind
  of evNull: sqlNull()
  of evText: sqlText(value.text)
  of evInt: sqlInt(value.number)
  of evReal: sqlFloat(value.real)

proc extensionInsertStatement*(tableName: string; row: ExtensionRow): string =
  ## The insert for one extension row, in the byte form of a bound statement
  ## (``sqlite_inproc.encodeBound``). The key columns are RunQuota's; every
  ## other column name in the result arrived in ``row.columns`` and was
  ## checked to be a storable identifier by the caller. Every VALUE is bound,
  ## never written into the SQL.
  var columns = @[keyHostColumn, keyExecutionColumn]
  var values = @[sqlText(row.hostId), sqlText(row.executionId)]
  var marks = @["?", "?"]
  for i, name in row.columns:
    columns.add(name)
    values.add(boundValue(row.values[i]))
    marks.add("?")
  encodeBound(bound("insert into " & tableName & " (" & columns.join(", ") &
    ") values (" & marks.join(", ") & ")", values))

proc runExtensionInsertStatement*(tableName: string;
                                  row: RunExtensionRow): string =
  ## ``extensionInsertStatement`` for a run-keyed table. ``or ignore``: the
  ## run and the index are the row's key, so a row sent twice is the same
  ## row, written once.
  var columns = @[keyHostColumn, keyRunColumn, keyRowIndexColumn]
  var values = @[sqlText(row.hostId), sqlText(row.runId),
    sqlInt(row.rowIndex)]
  var marks = @["?", "?", "?"]
  for i, name in row.columns:
    columns.add(name)
    values.add(boundValue(row.values[i]))
    marks.add("?")
  encodeBound(bound("insert or ignore into " & tableName & " (" &
    columns.join(", ") & ") values (" & marks.join(", ") & ")", values))

proc startedBefore*(cutoffUnixMillis: int64): DoomedExecutions =
  DoomedExecutions(kind: dkStartedBefore, cutoffUnixMillis: cutoffUnixMillis)

proc beyondNewest*(keepNewest: int64): DoomedExecutions =
  DoomedExecutions(kind: dkBeyondNewest, keepNewest: max(0'i64, keepNewest))

proc doomedExecutionsClause*(hostId: string;
                             doomed: DoomedExecutions): string =
  ## The ``where`` clause naming the doomed executions of one host.
  ##
  ## Every column in it belongs to ``executions``, which is a spine table
  ## RunQuota owns; nothing here knows an extension column. The row-count
  ## arm's ordering is TOTAL — ``started_at`` then the execution id — so
  ## two hosts with the same timestamps do not get different answers on
  ## different runs, which a merge asserting order-independence would
  ## otherwise see as a difference.
  let host = keyHostColumn & " = " & encodeText(hostId)
  case doomed.kind
  of dkStartedBefore:
    host & " and started_at_unix_millis < " &
      encodeInt(doomed.cutoffUnixMillis)
  of dkBeyondNewest:
    host & " and " & keyExecutionColumn & " not in (select " &
      keyExecutionColumn & " from executions where " & host &
      " order by started_at_unix_millis desc, " & keyExecutionColumn &
      " desc limit " & encodeInt(doomed.keepNewest) & ")"

proc extensionCascadeWhere*(tableName, hostId: string;
                            doomed: DoomedExecutions): string =
  ## The retention cascade for one extension table.
  ##
  ## It selects the doomed rows BY THE SPINE KEY and by nothing else: the
  ## predicate lives entirely on ``executions``, so retention is decided by
  ## the spine and merely applied here. An extension column appearing in
  ## this statement would mean RunQuota had an opinion about which of a
  ## product's rows are worth keeping.
  "delete from " & tableName & " where (" & keyHostColumn & ", " &
    keyExecutionColumn & ") in (select " & keyHostColumn & ", " &
    keyExecutionColumn & " from executions where " &
    doomedExecutionsClause(hostId, doomed) & ");"

proc extensionCascadeStatement*(tableName, hostId: string;
                                startedBeforeUnixMillis: int64): string =
  ## The age-bounded cascade, which is the shape the extension mechanism
  ## shipped with.
  extensionCascadeWhere(tableName, hostId,
    startedBefore(startedBeforeUnixMillis))

proc carriedCascadeStatement*(hostId: string;
                              doomed: DoomedExecutions): string =
  ## The same cascade, into the merge quarantine.
  ##
  ## Carried rows are facts about an execution whose schema this database
  ## does not have, and retention is not excused from them: leaving them
  ## behind would orphan rows no query can reach and no later pass would
  ## find, because the pass is driven by the parent.
  "delete from " & carriedExtensionTable & " where (" & keyHostColumn &
    ", " & keyExecutionColumn & ") in (select " & keyHostColumn & ", " &
    keyExecutionColumn & " from executions where " &
    doomedExecutionsClause(hostId, doomed) & ");"

# ---------------------------------------------------------------------------
# Registration and migration
# ---------------------------------------------------------------------------

proc extensionRegistryEntry*(store: ObservationStore;
    extensionId: string): Option[ExtensionRegistryRow] =
  ## What the DATABASE says about this extension, which is the only thing
  ## that decides what it can store.
  ##
  ## WHATEVER IT FINDS IS REMEMBERED, so that the row path below can ask
  ## the same question without spawning `sqlite3` again. The remembering
  ## happens here, on the authoritative read, and nowhere else: an entry
  ## this process has not read out of the database never enters the map.
  for row in store.readExtensionRegistry():
    store.knownExtensions[row.extensionId] = row
    if row.extensionId == extensionId:
      result = some(row)

proc rememberExtension*(store: ObservationStore;
                        row: ExtensionRegistryRow) =
  ## Records what a registry row became after this process WROTE it.
  ##
  ## Registration and migration are the two statements that change the
  ## registry, and both know exactly what they left behind. Re-reading the
  ## database to discover it would be one more spawn to learn something
  ## already in hand.
  store.knownExtensions[row.extensionId] = row

proc declarationHandle*(store: ObservationStore): ObservationStore =
  ## A second handle on the same store file, for running a declaration on a
  ## thread that does not own ``store``.
  ##
  ## SOUND BECAUSE THE STORE IS PATH-ADDRESSED: every statement opens the
  ## file by ``path`` (the observation writer and the retention sweeper
  ## rely on the same fact), so a handle is its path, its verdict and what
  ## it has learned. The copy starts with an empty ``knownExtensions`` and a
  ## zero ``registryReads``; the owner of ``store`` folds back whatever it
  ## needs from it.
  if store.isNil:
    return nil
  ObservationStore(path: store.path, status: store.status,
    report: store.report, schemaVersion: store.schemaVersion)

proc knownExtensionRegistryEntry*(store: ObservationStore;
    extensionId: string): Option[ExtensionRegistryRow] =
  ## The registry entry for one extension, answered FROM MEMORY when this
  ## process has already established it, and from the database when it has
  ## not.
  ##
  ## WHY THIS IS SOUND, AND IT RESTS ON TWO FACTS RATHER THAN ON LUCK.
  ## `runquotad` is one per host and is the only sanctioned writer of this
  ## store, so `extension_registry` changes only where this file changes
  ## it — and every one of those places records what it did, immediately
  ## above. And a row may not be written for an extension that was never
  ## declared: `declareExtension` runs first, over the socket, and its read
  ## is the authoritative one that fills this map. So an entry served from
  ## memory is an entry this process read or wrote, not a guess about a
  ## database somebody else may have moved underneath it.
  ##
  ## A MISS STILL ASKS THE DATABASE, which is what keeps every refusal
  ## reachable. A row naming an extension nobody declared finds nothing
  ## here, falls through to the real read, and is refused as
  ## `ewNotRegistered` exactly as before.
  if store.knownExtensions.hasKey(extensionId):
    return some(store.knownExtensions[extensionId])
  store.extensionRegistryEntry(extensionId)

proc extensionTableExists*(store: ObservationStore;
                           tableName: string): bool =
  let rows = store.runQuery(
    "select count(*) from sqlite_master where type = 'table' and name = " &
      encodeText(tableName) & ";")
  rows.len == 1 and rows[0].len == 1 and rows[0][0].strip() == "1"

proc ladderCovers(declaration: ExtensionDeclaration; upTo: int64): bool =
  ## Whether the declaration carries the steps to reach version ``upTo``.
  ## This is what "a version this database can store" means: a version is
  ## storable exactly when there is a step for every version below it.
  upTo >= 1 and declaration.steps.len >= int(upTo)

proc declarationRefusal*(declaration: ExtensionDeclaration): string =
  ## Why this declaration's ladder breaks a rule of the data form, or "".
  ## Checked over the steps up to the declared version, which are the only
  ## steps a declaration ever runs.
  ladderRefusal(declaration.extensionId, declaration.steps,
    int(declaration.schemaVersion))

proc ladderDigest*(ladder: string): string =
  ## The digest of a ladder's byte form (``encodeLadder``), in the store's
  ## identity style: ``sha256:`` and 64 lowercase hex digits.
  "sha256:" & sha256Hex(ladder)

proc declaredLadder(declaration: ExtensionDeclaration; upTo: int64): string =
  ## The byte form of the declaration's first ``upTo`` steps, which is what
  ## the registry records for a declaration that reached version ``upTo``.
  encodeLadder(declaration.steps[0 ..< min(int(upTo),
    declaration.steps.len)])

proc registeredSteps*(row: ExtensionRegistryRow;
                      steps: var seq[LadderStep]): bool =
  ## The ladder the registry recorded for ``row``, decoded. False when none
  ## is recorded (an extension registered while ladders were SQL text) or
  ## the recorded bytes do not decode.
  row.ladder.len > 0 and decodeLadder(row.ladder, steps)

proc releasableColumns*(row: ExtensionRegistryRow): seq[string] =
  ## The columns the registered ladder marks RELEASABLE, in the order the
  ## ladder marks them (where a column is declared, or by a later step's
  ## release, which reaches every row the column holds, whenever written,
  ## once the store is at that step's version): the owning product's
  ## statement that each carries no path, branch name or command shape,
  ## which an export policy that redacts extension text reads. Empty when no ladder is recorded, so an
  ## extension whose ladder RunQuota never saw has nothing releasable.
  var steps: seq[LadderStep]
  if row.registeredSteps(steps):
    result = releasableColumns(steps, steps.len)

proc ladderConflicts(registered: ExtensionRegistryRow;
                     declaration: ExtensionDeclaration): bool =
  ## Whether the declaration's steps differ from the registered ladder for
  ## the versions both cover. The registered ladder holds the steps up to
  ## the registered version; a declaration of an older version covers fewer
  ## and is compared on those, one of a newer version on all of them. A
  ## registry with no ladder recorded conflicts with nothing. A recorded
  ## ladder that no longer decodes conflicts with everything: the registry
  ## is RunQuota's own record, and a declaration is never measured against
  ## a record it cannot read.
  if registered.ladder.len == 0:
    return false
  var recorded: seq[LadderStep]
  if not decodeLadder(registered.ladder, recorded):
    return true
  let shared = min(min(recorded.len, declaration.steps.len),
    int(declaration.schemaVersion))
  encodeLadder(recorded[0 ..< shared]) !=
    encodeLadder(declaration.steps[0 ..< shared])

proc recordLadderStatement(extensionId, ladder: string): string =
  ## The registry update that records ``ladder`` for ``extensionId``.
  "update extension_registry set ladder = x'" & ladder.toHex() &
    "', ladder_digest = " & encodeText(ladderDigest(ladder)) &
    " where extension_id = " & encodeText(extensionId) & ";\n"

const registryMovedConstraint* = "rq_registry_moved"
  ## The name SQLite reports when the registry row a declaration read was
  ## changed before its write: another process declared the same extension
  ## in between.

proc registryUnmovedGate*(update: string): string =
  ## ``update`` (one registry update whose WHERE names the row exactly as
  ## it was read), then a statement that ABORTS the declaration's
  ## transaction unless the update changed that row. The registry is read
  ## outside the transaction, so a write must not land on a row another
  ## declarer moved in between: that one's ladder would be overwritten
  ## without ever being compared.
  "create temp table rq_registry_gate (ok integer constraint " &
    registryMovedConstraint & " check (ok = 1));\n" & update &
    "insert into rq_registry_gate select changes();\n"

proc tableColumnsMatch(store: ObservationStore; tableName: string;
                       steps: openArray[LadderStep]; upTo: int): bool =
  ## Whether the table has exactly the columns the first ``upTo`` steps
  ## compose. Asked before a ladder is recorded for a table an older SQL
  ## ladder created, so the record describes the table that exists.
  var expected = ladderColumnNames(steps, upTo)
  var actual: seq[string] = @[]
  for row in store.runQuery("select hex(name) from pragma_table_info(" &
      encodeText(tableName) & ");"):
    if row.len != 1: return false
    try: actual.add(parseHexStr(row[0].strip()))
    except ValueError: return false
  expected.sort()
  actual.sort()
  expected == actual

proc declarationFailure(store: ObservationStore): ExtensionOutcome =
  ## What a declaration that failed to run is answered. The shape gate, a
  ## step that failed (or that the guard refused) and contention are told
  ## apart by the error the store recorded: one says the table is not
  ## joinable to the spine, one that its DDL did not run, and a busy
  ## timeout is not a verdict on the declaration at all ("not now").
  if isContention(store.lastError): eoUnavailable
  elif registryMovedConstraint in store.lastError: eoUnavailable
  elif extensionShapeConstraint in store.lastError: eoRefusedShape
  else: eoRefusedMigrationFailed

proc declareExtension*(store: ObservationStore;
                       declaration: ExtensionDeclaration): ExtensionOutcome =
  ## Registers ``declaration``, creating or migrating its table as needed,
  ## and returns what happened.
  ##
  ## The version comparison is against the REGISTRY, which records what
  ## this database actually carries:
  ##
  ## * equal — nothing to do;
  ## * older — accepted, and the table is left alone. An older client
  ##   writes the columns it knows and the rest take their declared
  ##   defaults, which is well defined; refusing it would make every schema
  ##   bump a flag day for every client on the host.
  ## * newer, with the steps to get there — the extension migrates, ON ITS
  ##   OWN, with the spine untouched;
  ## * newer, without them — REFUSED. There is no route to that version, so
  ##   the alternative is writing rows into a shape that is not the one the
  ##   client described while the registry claims otherwise.
  if not store.captureEnabled:
    return eoUnavailable
  if not isStorableIdentifier(declaration.extensionId):
    return eoRefusedIdentifier
  if declaration.schemaVersion < 1:
    return eoRefusedUnstorableVersion

  let tableName = extensionTableName(declaration.extensionId)
  # THE AUTHORITATIVE READ, AND IT STAYS ONE. This is the read that fills
  # `knownExtensions`, so the row path below can be answered from memory
  # only because this one was answered from the database. It happens once
  # per declaration -- once per client, per session -- and not once per
  # observed execution, which is the distinction the whole arrangement
  # exists to draw.
  let existing = store.extensionRegistryEntry(declaration.extensionId)
  let registeredAt = unixMillisNow()

  if existing.isNone:
    # A NEW extension's id also holds no `__`, so its table name can never
    # be another extension's index name. An extension registered before
    # that rule keeps its id.
    if not isExtensionIdentifier(declaration.extensionId):
      return eoRefusedIdentifier
    if not ladderCovers(declaration, declaration.schemaVersion):
      return eoRefusedUnstorableVersion
    if declarationRefusal(declaration).len > 0:
      return eoRefusedFormat
    let guarded = composeSteps(declaration.extensionId, declaration.steps, 0,
      int(declaration.schemaVersion)).join("\n")
    var after =
      if isRunKeyed(declaration.steps): runExtensionShapeGate(tableName)
      else: extensionShapeGate(tableName)
    let ladder = declaration.declaredLadder(declaration.schemaVersion)
    after.add("insert into extension_registry (extension_id, schema_version, " &
      "owner, table_name, registered_at_unix_millis, ladder, ladder_digest) " &
      "values (" &
      encodeText(declaration.extensionId) & ", " &
      encodeInt(declaration.schemaVersion) & ", " &
      encodeText(declaration.owner) & ", " & encodeText(tableName) & ", " &
      encodeInt(registeredAt) & ", x'" & ladder.toHex() & "', " &
      encodeText(ladderDigest(ladder)) & ");\n")
    after.add("commit;\n")
    if not store.executeDeclaration(guarded, after, tableName):
      return store.declarationFailure()
    store.rememberExtension(ExtensionRegistryRow(
      extensionId: declaration.extensionId,
      schemaVersion: declaration.schemaVersion,
      owner: declaration.owner,
      tableName: tableName,
      registeredAtUnixMillis: registeredAt,
      ladder: ladder,
      ladderDigest: ladderDigest(ladder)))
    return eoCreated

  let registered = existing.get
  # THE OWNER IS WRITTEN ONCE AND CHECKED EVERY TIME AFTER. It was
  # previously written at first registration and never compared again, so a
  # second client declaring the same id under a different owner was
  # silently accepted and wrote into the first one's table -- which is what
  # a forked copy of a shared extension constant looks like from here, and
  # exactly what framework neutrality asks two runners NOT to do
  # accidentally. Two runners
  # that legitimately share one generic extension share one owner constant
  # precisely so that this comparison holds for them; a runner that spelled
  # its own would be the case this refuses.
  #
  # REFUSED BEFORE ANYTHING RUNS, so the store is left exactly as it was:
  # a declaration that fails must roll back to the state before it.
  if declaration.owner != registered.owner:
    return eoRefusedOwner
  if not store.extensionTableExists(tableName):
    # The registry claims a table that is not there. Creating it now would
    # mean guessing which of the client's steps the missing table was built
    # from, and the honest answer is that this database cannot store the
    # extension at all.
    return eoRefusedShape
  # A LADDER THAT BREAKS A RULE IS REFUSED EVEN WHEN NOTHING WOULD RUN: an
  # up-to-date or older declaration composes no DDL, but it is still a
  # declaration, and one that breaks a rule of the data form is refused.
  # The rules of the STEPS: a registered id keeps its id even when it
  # predates the rule on ids, but never escapes the rules of its ladder.
  let covers = ladderCovers(declaration, declaration.schemaVersion)
  if covers and stepsRefusal(declaration.steps,
      int(declaration.schemaVersion)).len > 0:
    return eoRefusedFormat
  # ONE ID AND VERSION NAME ONE SCHEMA. Checked before the version
  # comparison, so an up-to-date or older declaration with another ladder is
  # refused too, and REFUSED BEFORE ANYTHING RUNS.
  if ladderConflicts(registered, declaration):
    return eoRefusedLadderConflict
  if declaration.schemaVersion == registered.schemaVersion:
    if registered.ladder.len == 0 and covers:
      # A TABLE AN OLDER LADDER CREATED gets its ladder recorded by the
      # first data-form declaration of its version: the product's own
      # statement of the table it already has, and the only source of its
      # releasable marks. Only when the steps compose exactly the columns
      # the table has; a ladder that describes another table conflicts
      # with the one registered. Nothing else changes.
      if not store.tableColumnsMatch(tableName, declaration.steps,
          int(declaration.schemaVersion)):
        return eoRefusedLadderConflict
      let ladder = declaration.declaredLadder(declaration.schemaVersion)
      var after = registryUnmovedGate(recordLadderStatement(
        declaration.extensionId, ladder).replace(";\n",
        " and ladder is null and schema_version = " &
        encodeInt(registered.schemaVersion) & ";\n"))
      after.add("commit;\n")
      if not store.executeDeclaration("", after, tableName):
        return store.declarationFailure()
      var recorded = registered
      recorded.ladder = ladder
      recorded.ladderDigest = ladderDigest(ladder)
      store.rememberExtension(recorded)
    return eoUpToDate
  if declaration.schemaVersion < registered.schemaVersion:
    return eoAcceptedOlder
  if not covers:
    return eoRefusedUnstorableVersion
  if registered.ladder.len == 0 and not store.tableColumnsMatch(tableName,
      declaration.steps, int(registered.schemaVersion)):
    # A table an older ladder created is migrated only by a ladder whose
    # steps up to its version compose the columns it has: those steps are
    # recorded as its ladder below.
    return eoRefusedLadderConflict

  let guarded = composeSteps(declaration.extensionId, declaration.steps,
    int(registered.schemaVersion), int(declaration.schemaVersion)).join("\n")
  let ladder = declaration.declaredLadder(declaration.schemaVersion)
  # The version moves only from the version read, and the ladder only from
  # the ladder read (none, or the one compared above).
  var after = registryUnmovedGate("update extension_registry set " &
    "schema_version = " & encodeInt(declaration.schemaVersion) &
    " where extension_id = " & encodeText(declaration.extensionId) &
    " and schema_version = " & encodeInt(registered.schemaVersion) &
    " and " & (if registered.ladder.len == 0: "ladder is null"
    else: "ladder = x'" & registered.ladder.toHex() & "'") &
    ";\n")
  after.add(recordLadderStatement(declaration.extensionId, ladder))
  after.add(if isRunKeyed(declaration.steps): runExtensionShapeGate(tableName)
    else: extensionShapeGate(tableName))
  after.add("commit;\n")
  if not store.executeDeclaration(guarded, after, tableName):
    return store.declarationFailure()
  var migrated = registered
  migrated.schemaVersion = declaration.schemaVersion
  migrated.ladder = ladder
  migrated.ladderDigest = ladderDigest(ladder)
  store.rememberExtension(migrated)
  eoMigrated

# ---------------------------------------------------------------------------
# Writing and reading extension rows
# ---------------------------------------------------------------------------

proc admitExtensionRow*(store: ObservationStore;
                        declaration: ExtensionDeclaration;
                        row: ExtensionRow):
    tuple[outcome: ExtensionWrite; statement: string] =
  ## Every check ``insertExtensionRow`` makes, WITHOUT executing anything,
  ## returning the statement that would be run.
  ##
  ## Split out for the write path reprobuild's action extension table
  ## needs and for no other reason. The
  ## background observation writer is PATH-ADDRESSED — it must not touch
  ## the ``ObservationStore`` ref owned by the daemon thread — so the
  ## checks, every one of which needs the registry, have to happen on the
  ## daemon thread while the statement is executed later by the writer.
  ## Splitting is the only way to keep ONE copy of those checks; a second
  ## validating path is a second thing to keep correct, and the one that
  ## drifted would be the one nothing tested.
  ##
  ## A client declaring a version NEWER than the registry carries is
  ## refused here and not silently written: its row is shaped for a table
  ## this database does not have, so every column the newer version added
  ## would be dropped on the floor and the row would read afterwards as a
  ## complete observation of an older schema. An OLDER or equal declaration
  ## is written — the columns it does not know take their declared
  ## defaults, which is the whole point of a forward-only ladder.
  if not store.captureEnabled:
    return (ewUnavailable, "")
  if not isStorableIdentifier(declaration.extensionId):
    return (ewRefusedRow, "")
  if row.columns.len != row.values.len:
    return (ewRefusedRow, "")
  for name in row.columns:
    if not isStorableIdentifier(name) or
        name == keyHostColumn or name == keyExecutionColumn:
      return (ewRefusedRow, "")
  # FROM MEMORY WHEN THIS PROCESS ALREADY KNOWS, and that is the whole of
  # the difference between a row costing microseconds and a row costing a
  # `sqlite3` process.
  #
  # THE DEFECT THIS REPLACES. Every admitted row read the registry out of
  # the database to learn two things -- that the extension is registered,
  # and what version the registry carries -- neither of which can change
  # while a client is sending rows for an extension it has already
  # declared. Rows arrive one per observed execution and are ONE-WAY, so
  # the spawn was invisible to the sender and to every latency figure
  # derived from round trips; it surfaced only as the next request on the
  # connection waiting behind the backlog, which in a real build is
  # `CloseSession`. Measured at 21 ms per row on the development host, or
  # 1.4 seconds for a 64-action build, all of it under the daemon-wide
  # lock every other connection is waiting on.
  let existing = store.knownExtensionRegistryEntry(declaration.extensionId)
  if existing.isNone:
    return (ewNotRegistered, "")
  # A ROW OF THE OTHER SHAPE: an execution's row has no run key to put in a
  # run-keyed table.
  if existing.get.isRunKeyed:
    return (ewRefusedRow, "")
  if declaration.schemaVersion > existing.get.schemaVersion:
    return (ewRefusedUnstorableVersion, "")
  let tableName = extensionTableName(declaration.extensionId)
  (ewWritten, extensionInsertStatement(tableName, row))

proc admitRunExtensionRow*(store: ObservationStore;
                           declaration: ExtensionDeclaration;
                           row: RunExtensionRow):
    tuple[outcome: ExtensionWrite; statement: string] =
  ## ``admitExtensionRow`` for a run-keyed extension: the same checks, in
  ## the same order, and the table must be run-keyed.
  if not store.captureEnabled:
    return (ewUnavailable, "")
  if not isStorableIdentifier(declaration.extensionId):
    return (ewRefusedRow, "")
  if row.columns.len != row.values.len or row.rowIndex < 0 or
      row.runId.len == 0:
    return (ewRefusedRow, "")
  for name in row.columns:
    if not isStorableIdentifier(name) or name in [keyHostColumn,
        keyExecutionColumn, keyRunColumn, keyRowIndexColumn]:
      return (ewRefusedRow, "")
  let existing = store.knownExtensionRegistryEntry(declaration.extensionId)
  if existing.isNone:
    return (ewNotRegistered, "")
  if not existing.get.isRunKeyed:
    return (ewRefusedRow, "")
  if declaration.schemaVersion > existing.get.schemaVersion:
    return (ewRefusedUnstorableVersion, "")
  (ewWritten, runExtensionInsertStatement(
    extensionTableName(declaration.extensionId), row))

proc insertExtensionRow*(store: ObservationStore;
                         declaration: ExtensionDeclaration;
                         row: ExtensionRow): ExtensionWrite =
  ## Writes one extension row on behalf of a client declaring
  ## ``declaration.schemaVersion``. Admission and execution, in the
  ## synchronous shape the extension mechanism shipped with.
  let admitted = store.admitExtensionRow(declaration, row)
  if admitted.outcome != ewWritten:
    return admitted.outcome
  if not store.runStatement(admitted.statement):
    return ewRejected
  ewWritten

proc readExtensionColumns*(store: ObservationStore; extensionId: string;
                           columns: openArray[string]): seq[seq[string]] =
  ## Reads ``columns`` out of an extension table on the caller's
  ## instruction, ordered by the spine key.
  ##
  ## Every value comes back as the text SQLite renders it as, and SQL NULL
  ## comes back as ``nullMarker`` so that it stays distinguishable from the
  ## empty string. RunQuota carries the value; it does not parse it, and it
  ## does not know which of these columns is a duration and which is a name.
  if not isStorableIdentifier(extensionId):
    return @[]
  var selected: seq[string] = @[]
  for name in columns:
    if not isStorableIdentifier(name):
      return @[]
    selected.add(selectText(name))
  if selected.len == 0:
    return @[]
  let entry = store.extensionRegistryEntry(extensionId)
  let order = extensionKeyOf(entry.isSome and entry.get.isRunKeyed)
  for row in store.runQuery("select " & selected.join(" || '|' || ") &
      " from " & extensionTableName(extensionId) & " order by " &
      order.join(", ") & ";"):
    var decoded: seq[string] = @[]
    for field in row:
      decoded.add(if field.isNullField: nullMarker else: decodeText(field))
    result.add(decoded)

proc extensionRowCount*(store: ObservationStore; extensionId: string): int64 =
  ## How many rows the extension table holds, or ``-1`` if it cannot be
  ## counted. Retention asserts against this, so "the cascade removed the
  ## rows" can be told apart from "there were never any rows".
  if not isStorableIdentifier(extensionId):
    return -1
  let rows = store.runQuery("select count(*) from " &
    extensionTableName(extensionId) & ";")
  if rows.len != 1 or rows[0].len != 1:
    return -1
  try:
    parseBiggestInt(rows[0][0].strip())
  except ValueError:
    -1

# ---------------------------------------------------------------------------
# Retention cascade
# ---------------------------------------------------------------------------

proc pruneExecutions*(store: ObservationStore; hostId: string;
                      doomed: DoomedExecutions): PruneOutcome =
  ## Removes every execution of ``hostId`` in the doomed set, and every
  ## extension row and carried row that belonged to one.
  ##
  ## THE CASCADE IS DRIVEN BY THE REGISTRY, not by a list in this file. An
  ## extension RunQuota has never heard of is still pruned, because the
  ## registry is what says which tables exist; a hardcoded list would prune
  ## the extensions somebody remembered and orphan the rest.
  ##
  ## It is ONE transaction. A cascade that removed the spine rows and then
  ## crashed would leave extension rows referring to executions that no
  ## longer exist — rows no query can reach and no later pass would find,
  ## because the pass is driven by the parent.
  result = PruneOutcome(pruned: false, executionsRemoved: 0,
                        extensionRowsRemoved: 0, carriedRowsRemoved: 0,
                        extensionsCascaded: @[], detail: "")
  if not store.captureEnabled:
    result.detail = "store is not open"
    return
  if hostId.len == 0:
    result.detail = "no host"
    return

  let clause = doomedExecutionsClause(hostId, doomed)
  let membership = "(" & keyHostColumn & ", " & keyExecutionColumn &
    ") in (select " & keyHostColumn & ", " & keyExecutionColumn &
    " from executions where " & clause & ")"

  # Discover registered tables together. Missing extension tables remain
  # absent from the cascade, without a SQLite process per existence check.
  inc store.registryReads
  # ONLY EXECUTION-KEYED TABLES: a run-keyed table has no execution to
  # cascade from, and runs are never pruned (§ Retention), so its rows
  # live as long as their run. Told by the table's columns, which is how
  # the shape gate tells them too.
  let registry = runSqlite(store.path,
    "select " & selectText("r.extension_id") &
    " from extension_registry r join sqlite_master m on m.type = 'table' " &
    "and m.name = " & encodeText(extensionTablePrefix) &
    " || r.extension_id where exists (select 1 from pragma_table_info(m.name) " &
    "where name = " & encodeText(keyExecutionColumn) & ") " &
    "order by r.extension_id;")
  if not registry.ok:
    result.detail = "retention registry could not be read: " &
        registry.error.strip()
    return
  var extensionIds: seq[string] = @[]
  for row in splitRows(registry.output):
    if row.len != 1:
      result.detail = "retention registry could not be decoded"
      return
    try:
      let id = decodeText(row[0])
      if isStorableIdentifier(id):
        extensionIds.add(id)
    except ValueError:
      result.detail = "retention registry could not be decoded"
      return

  # All accounting reads share one snapshot and one child process. The
  # deletion itself still uses the existing atomic write/degradation path.
  var countStatements = @[
    "select count(*) from executions where " & clause & ";",
    "select count(*) from " & carriedExtensionTable & " where " & membership & ";"]
  var sql = "begin immediate;\n"
  for id in extensionIds:
    let tableName = extensionTableName(id)
    countStatements.add("select count(*) from " & tableName &
      " where " & membership & ";")
    sql.add(extensionCascadeWhere(tableName, hostId, doomed) & "\n")

  # Separate SELECTs avoid a column/compound-query limit on extension count.
  let counted = store.runQuery("begin;\n" & countStatements.join("\n") &
    "\ncommit;")
  if counted.len != countStatements.len:
    result.detail = "retention row counts could not be read"
    return
  var counts: seq[int64] = @[]
  for row in counted:
    if row.len != 1:
      result.detail = "retention row counts could not be read"
      return
    try:
      counts.add(parseBiggestInt(row[0].strip()))
    except ValueError:
      result.detail = "retention row counts could not be decoded"
      return
  result.executionsRemoved = counts[0]
  result.carriedRowsRemoved = counts[1]
  for count in counts[2 .. ^1]:
    result.extensionRowsRemoved += count
  result.extensionsCascaded = extensionIds
  sql.add(carriedCascadeStatement(hostId, doomed) & "\n")
  # CPU profiles are spine rows keyed by their execution: removed in the
  # same transaction, before their parents, so the foreign key holds.
  sql.add("delete from " & cpuProfileTable & " where (host_id, " &
    "execution_id) in (select host_id, execution_id from executions where " &
    clause & ");\n")
  # Memory profiles (schema 8): the same rule as CPU profiles.
  sql.add("delete from " & memoryProfileTable & " where (host_id, " &
    "execution_id) in (select host_id, execution_id from executions where " &
    clause & ");\n")

  sql.add("delete from executions where " & clause & ";\n")
  sql.add("commit;\n")

  let deleted = store.runStatement(sql)
  # THE PUBLISHED AGGREGATE'S FOLDS MAY HAVE COUNTED THE ROWS THIS REMOVED,
  # so they are discarded after EVERY attempt, whatever it answered and
  # whatever ``counts`` said. ``counts`` is read before the delete's own
  # transaction, so it cannot see rows the observation writer committed in
  # between; a count bound at its steady state reads 0 doomed rows and
  # then deletes the ones that commit next. A fold re-read from the store
  # costs one query per key; a fold that kept a removed row would publish
  # a count and a peak the socket no longer answers, for the daemon's
  # lifetime (``aggregate_fold``).
  discardAggregateFolds()
  if not deleted:
    result.executionsRemoved = 0
    result.extensionRowsRemoved = 0
    result.carriedRowsRemoved = 0
    result.detail = store.lastError
    return
  result.pruned = true

proc pruneExecutionsBefore*(store: ObservationStore; hostId: string;
                            startedBeforeUnixMillis: int64): PruneOutcome =
  ## The age-bounded pass, which is the shape the extension mechanism
  ## shipped with.
  store.pruneExecutions(hostId, startedBefore(startedBeforeUnixMillis))
