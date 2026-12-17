## Who may read the fleet store through the hub's read API.
##
## The operator issues a reader a token with `runquota-hubd readers add
## NAME` (`addReader`). Like a host token it is 32 random bytes from the
## operating system, and the registry keeps only its SHA-256: a request's
## bearer is hashed and compared in the hub's memory, so the token's text
## never reaches ClickHouse, not even as a query parameter, which ClickHouse
## logs.
##
## HOST TOKENS ARE NEVER READER TOKENS. The two carry different
## prefixes and live in different tables, and neither is ever looked up in
## the other's: a host token on a read route is refused as a host token, and
## a reader token on ingest is an unknown token there.
##
## `readers remove NAME` does not delete a row: it writes a newer version
## of the reader's row marked removed (`ReplacingMergeTree(version)`, read
## with `FINAL`), so removal takes effect at the next request and the
## registry keeps who was a reader and when.

import std/[options, strutils, sysrand]

import runquota_core/sha256
import ./clickhouse
import ./hub_table
import ./registry
import ./rowbinary

const
  readerTokenPrefix* = "rqfr_"
  readerColumns = ["reader_name", "token_sha256", "added_at_unix_millis",
    "removed", "version"]

type
  Reader* = object
    name*: string
    addedAtUnixMillis*: int64
    removed*: bool
    tokenSha256: string
    version: int64

  ReaderRegistry* = object
    readers*: seq[Reader]
      ## By name, removed ones included.

proc readerTables*(): seq[HubTable] =
  ## The reader registry, created with the hub's other tables
  ## (`ddl.createFleetSchema`).
  proc col(name, chType: string): HubColumn =
    HubColumn(name: name, chType: chType, hubOnly: true)
  @[HubTable(name: "reader_registry", columns: @[col("reader_name", "String"),
    col("token_sha256", "String"), col("added_at_unix_millis", "Int64"),
    col("removed", "UInt8"), col("version", "Int64")],
    key: @["reader_name"],
    engine: "ReplacingMergeTree(version) ORDER BY reader_name")]

proc loadReaders*(ch: ClickHouse): ReaderRegistry =
  ## Every reader, as of now. Read whole for each request, as the host
  ## registry is, so `readers add` and `readers remove` take effect at the
  ## next request.
  let text = ch.execute("SELECT reader_name, token_sha256, " &
    "added_at_unix_millis, removed, version FROM reader_registry FINAL " &
    "ORDER BY reader_name FORMAT TSV")
  for line in text.splitLines():
    if line.len == 0:
      continue
    let f = line.split('\t')
    if f.len != readerColumns.len:
      raise newException(RegistryError, "unreadable reader row")
    try:
      result.readers.add(Reader(name: f[0], tokenSha256: f[1],
        addedAtUnixMillis: parseBiggestInt(f[2]), removed: f[3] == "1",
        version: parseBiggestInt(f[4])))
    except ValueError:
      raise newException(RegistryError, "unreadable reader row")

proc sameDigest(a, b: string): bool =
  ## Constant-time over equal lengths, as the host registry's comparison.
  if a.len != b.len:
    return false
  var diff = 0
  for i in 0 ..< a.len:
    diff = diff or (ord(a[i]) xor ord(b[i]))
  diff == 0

proc isReaderTokenForm*(bearer: string): bool =
  ## Whether `bearer` has a reader token's form: the prefix and 64
  ## lowercase hex digits, as `newReaderToken` writes them. Only a value of
  ## that form is hashed.
  bearer.startsWith(readerTokenPrefix) and
    bearer.len == readerTokenPrefix.len + 64 and
    isLowerHex(bearer[readerTokenPrefix.len .. ^1])

proc authenticateReader*(registry: ReaderRegistry; bearer: string):
    Option[Reader] =
  ## The reader whose token `bearer` is, if any and not removed.
  if not isReaderTokenForm(bearer):
    return none(Reader)
  let presented = sha256Hex(bearer)
  for reader in registry.readers:
    if not reader.removed and sameDigest(presented, reader.tokenSha256):
      return some(reader)
  none(Reader)

proc activeTokenDigests*(registry: ReaderRegistry): seq[string] =
  ## The SHA-256 of every reader token not removed: what the hub's read
  ## workers seed their known readers with (`read_workers`).
  for reader in registry.readers:
    if not reader.removed:
      result.add(reader.tokenSha256)

proc newReaderToken(): string =
  var raw: array[32, byte]
  if not urandom(raw):
    raise newException(RegistryError,
      "the operating system's random source failed")
  result = readerTokenPrefix
  for b in raw:
    result.add(toHex(b.int, 2).toLowerAscii)

proc writeReader(ch: ClickHouse; reader: Reader) =
  var w: RowBinaryWriter
  w.putString(reader.name)
  w.putString(reader.tokenSha256)
  w.putInt64(reader.addedAtUnixMillis)
  w.putUInt8(if reader.removed: 1'u8 else: 0'u8)
  w.putInt64(reader.version)
  ch.insertRowBinary("reader_registry", readerColumns, w.buf)

proc addReader*(ch: ClickHouse; name: string; nowUnixMillis: int64): string =
  ## Issues `name` a reader token and returns it. The token is shown to the
  ## operator this once; the hub keeps its hash. A removed reader's name may
  ## be issued again, with a new token. Not for concurrent use: the operator
  ## runs one registry command at a time.
  if not isRegistryName(name):
    raise newException(RegistryError, "not a usable reader name")
  var version = nowUnixMillis
  for reader in ch.loadReaders().readers:
    if reader.name == name:
      if not reader.removed:
        raise newException(RegistryError, "reader " & name &
          " already holds a token; remove it first")
      version = max(version, reader.version + 1)
  result = newReaderToken()
  ch.writeReader(Reader(name: name, tokenSha256: sha256Hex(result),
    addedAtUnixMillis: nowUnixMillis, removed: false, version: version))

proc removeReader*(ch: ClickHouse; name: string; nowUnixMillis: int64) =
  ## Withdraws `name`'s token; the next request carrying it is refused.
  for reader in ch.loadReaders().readers:
    if reader.name == name and not reader.removed:
      var gone = reader
      gone.removed = true
      gone.version = max(reader.version + 1, nowUnixMillis)
      ch.writeReader(gone)
      return
  raise newException(RegistryError, "no reader named " & name)
