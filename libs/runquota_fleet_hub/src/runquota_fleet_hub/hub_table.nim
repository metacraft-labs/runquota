## A fleet table as the hub describes it: the artifact's, derived by
## `ddl`, and the hub's own, written by `registry`.

type
  HubColumn* = object
    name*: string
    chType*: string
      ## The ClickHouse type, `Nullable(...)` included.
    sqliteType*: string
      ## The type SQLite declares, which decides how a value is written back
      ## to SQLite (a `blob` column takes bytes, a text column text).
    hubOnly*: bool
      ## A column the hub adds (`users.host_id`), absent from SQLite.
    alias*: string
      ## For an `ALIAS` column, the expression ClickHouse computes it from
      ## when it is read (the time aliases of `ddl.physicalForm`); "" for a
      ## stored column. An alias column is never written.
    closedVocabulary*: bool
      ## The spine restricts this text column to a list (a CHECK ... IN), so
      ## its physical form is `LowCardinality(String)`.

  HubTable* = object
    name*: string
    columns*: seq[HubColumn]
    key*: seq[string]
      ## The merge key, in primary-key order; empty when the table has none.
    engine*: string
      ## The engine clause for a hub table that needs another one than the
      ## derived (`ReplacingMergeTree ORDER BY key`); "" for the derived.
    partition*: string
      ## The `PARTITION BY` expression; "" for none.
    indexes*: seq[string]
      ## Data-skipping index clauses (`INDEX <name> <expr> TYPE <type>
      ## GRANULARITY 1`).
    ttl*: string
      ## The `TTL` clause's expression, after the engine and its sorting
      ## key; "" for none.

proc isStored*(column: HubColumn): bool =
  ## A column that holds values (not an `ALIAS`).
  column.alias.len == 0
