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

  HubTable* = object
    name*: string
    columns*: seq[HubColumn]
    key*: seq[string]
      ## The merge key, in primary-key order; empty when the table has none.
    engine*: string
      ## The engine clause for a hub table that needs another one than the
      ## derived (`ReplacingMergeTree ORDER BY key`); "" for the derived.
