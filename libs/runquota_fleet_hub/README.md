# runquota_fleet_hub

The fleet hub's library: what `runquota-hubd` does with an artifact a host
ships, from the bytes on the wire to rows in ClickHouse. See
`docs/database.md`, "Shipping to the fleet store", for the host half.

- `rowbinary`: ClickHouse's `RowBinary` input format. Every value the hub
  inserts travels in it, so no value a host shipped is ever SQL text.
- `clickhouse`: a small client over ClickHouse's HTTP interface on
  loopback: fixed statements, typed query parameters, `RowBinary` inserts.

Its tests are a suite of their own, `hub-tests/`, run by
`just test-hub` inside the `hub` dev shell, which provides ClickHouse. They
need a real server and fail, never skip, without one.
