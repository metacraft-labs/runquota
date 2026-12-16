## ClickHouse's `RowBinary` input format, the one way the fleet hub sends
## values to ClickHouse.
##
## WHY A BINARY FORMAT. A value a host shipped must never become SQL text:
## spliced into a statement it is an injection, and even escaped it lands in
## ClickHouse's `system.query_log`, which records the text of every query and
## would keep an erased row there. `RowBinary` sends the values as a request
## body under a fixed `INSERT INTO <table> (<columns>) FORMAT RowBinary`
## statement, so the query text never carries a row.
##
## The format, per
## https://clickhouse.com/docs/en/interfaces/formats/RowBinary: rows one
## after another, each value in column order, with no delimiters.
## - `String`: the length as an unsigned LEB128 varint, then the bytes.
## - `Int64`, `UInt64`, `Float64`: 8 bytes, little-endian.
## - `UInt8`: 1 byte.
## - `Nullable(T)`: one byte, 1 for NULL (nothing follows) or 0 followed by
##   the value as `T`.

import std/options

type
  RowBinaryWriter* = object
    ## Rows accumulated as one request body.
    buf*: string

proc putUInt8*(w: var RowBinaryWriter; value: uint8) =
  w.buf.add(char(value))

proc putVarUInt*(w: var RowBinaryWriter; value: uint64) =
  ## Unsigned LEB128: seven bits per byte, low bits first, the high bit set
  ## on every byte but the last.
  var v = value
  while true:
    let low = uint8(v and 0x7f)
    v = v shr 7
    if v == 0:
      w.buf.add(char(low))
      return
    w.buf.add(char(low or 0x80))

proc putUInt64*(w: var RowBinaryWriter; value: uint64) =
  for i in 0 ..< 8:
    w.buf.add(char((value shr (8 * i)) and 0xff))

proc putInt64*(w: var RowBinaryWriter; value: int64) =
  ## Two's complement, little-endian, whatever the host's byte order.
  w.putUInt64(cast[uint64](value))

proc putFloat64*(w: var RowBinaryWriter; value: float64) =
  w.putUInt64(cast[uint64](value))

proc putRaw*(w: var RowBinaryWriter; bytes: string) =
  ## `bytes` as they are, with no length: a `FixedString(N)` value, whose
  ## length the column's type states.
  w.buf.add(bytes)

proc putString*(w: var RowBinaryWriter; value: string) =
  w.putVarUInt(uint64(value.len))
  w.buf.add(value)

proc putStringArray*(w: var RowBinaryWriter; values: openArray[string]) =
  ## `Array(String)`: the count as a VarUInt, then each string.
  w.putVarUInt(uint64(values.len))
  for v in values:
    w.putString(v)

proc putMap*(w: var RowBinaryWriter; entries: openArray[(string, int64)]) =
  ## A `Map(String, Int64)`, which RowBinary writes as an
  ## `Array(Tuple(String, Int64))`: the entry count, then each key and value
  ## (https://clickhouse.com/docs/en/interfaces/formats/RowBinary).
  w.putVarUInt(uint64(entries.len))
  for (key, value) in entries:
    w.putString(key)
    w.putInt64(value)

proc putNullableString*(w: var RowBinaryWriter; value: Option[string]) =
  if value.isNone:
    w.putUInt8(1)
  else:
    w.putUInt8(0)
    w.putString(value.get)

proc putNullableInt64*(w: var RowBinaryWriter; value: Option[int64]) =
  if value.isNone:
    w.putUInt8(1)
  else:
    w.putUInt8(0)
    w.putInt64(value.get)

proc putNullableFloat64*(w: var RowBinaryWriter; value: Option[float64]) =
  if value.isNone:
    w.putUInt8(1)
  else:
    w.putUInt8(0)
    w.putFloat64(value.get)
