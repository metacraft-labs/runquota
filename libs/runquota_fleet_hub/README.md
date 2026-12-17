# runquota_fleet_hub

The fleet hub's library: what `runquota-hubd` does with an artifact a host
ships, from the bytes on the wire to rows in ClickHouse. See
`docs/database.md`, "Shipping to the fleet store", for the host half.

- `rowbinary`: ClickHouse's `RowBinary` input format. Every value the hub
  inserts travels in it, so no value a host shipped is ever SQL text.
- `clickhouse`: a small client over ClickHouse's HTTP interface on
  loopback: fixed statements, typed query parameters, `RowBinary` inserts.
- `read_api` and `readers`: the read API (`GET /v1/stats/top`,
  `GET /v1/stats/export`) and its reader tokens (`runquota-hubd readers
  add|remove|list`). A read answers what the local daemon would answer to
  `runquota stats top|export`, so `runquota stats --fleet` renders it with
  the local code. The read API picks a fixed statement by which parameters
  are present, and the request's values travel only as an external data
  table. Every other path is refused (`hubd.routeTable`).
- `read_workers`: the small fixed pool of threads that answers every read
  route, the stats reads and the benchmark reads, so a read never holds the
  event loop on which ingest runs as the one writer. Reads in flight are
  capped for the hub and for each reader; a read over either cap is refused
  at once (`503 refused-busy`), never queued.

Its tests are a suite of their own, `hub-tests/`, run by
`just test-hub` inside the `hub` dev shell, which provides ClickHouse. They
need a real server and fail, never skip, without one.
