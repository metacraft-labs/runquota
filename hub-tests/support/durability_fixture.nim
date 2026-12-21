## What the durability tests share (`t_hub_durability`,
## `t_hub_durability_at_start`): reading the `possibly-lost` windows and the
## newest checkpoint back, and recording a batch.
##
## NOT A MOCK: every helper reads or writes the real fleet store through the
## hub's own ClickHouse client.

import runquota_fleet_hub

proc possiblyLost*(db: ClickHouse): string =
  ## Every `possibly-lost` row: fleet, host, window start and end, as TSV.
  db.execute("SELECT fleet_name, host_id, received_at_unix_millis, " &
    "lost_until_unix_millis FROM ingest_batches WHERE outcome = '" &
    possiblyLostOutcome & "' ORDER BY fleet_name FORMAT TSV")

proc batch*(db: ClickHouse; host: RegisteredHost; at: int64) =
  ## An accepted batch from `host`, received at `at`.
  db.recordBatch(IngestBatch(fleetName: host.fleetName, hostId: host.hostId,
    receivedAtUnixMillis: at, digest: "d", artifactBytes: 100,
    formatVersion: 1, outcome: acceptedOutcome))

proc newest*(db: ClickHouse): Checkpoint =
  ## The newest checkpoint; the store must hold one.
  doAssert db.readCheckpoint(result)
