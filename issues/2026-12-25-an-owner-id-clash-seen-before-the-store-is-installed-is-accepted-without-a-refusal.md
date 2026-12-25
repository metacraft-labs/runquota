# An owner-id clash seen before the store is installed is accepted without a refusal

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `agents` @ `cf917659`, by reading, 2026-12-25 |
| Area | the daemon's owner ledger (`libs/runquota_daemon/src/runquota_daemon/owners.nim`) |
| Expectation | a clash between a connection's principal and the stored owner under the same id is handled the same way whenever it is found |
| Kind | robustness |
| Severity | low: only within the start-up window before the observation store is installed, and only for a connection already open then |
| Source | review of the owner ledger |

## Observed

While the observation store is still being installed at start-up, a client's
`Hello` is kept in the owner ledger as a sighting that is not yet recorded.
When the store comes in, `seed` (`owners.nim` ~161-193) loads the stored
owners. A stored row that names a different principal under the same owner id
replaces the sighting, on purpose: the stored principal is the one every later
`Hello` is judged against. But the connection that made the earlier `Hello` is
not refused, and nothing records that the two disagreed.

The same disagreement found after the store is in place is refused by
`decide` (~195-205: "... is held by another principal in the owner table;
refusing ..."). Seeding runs at every start with capture on
(`runquota_daemon.nim` ~1113), and capture is on by default.

So, for the rest of that connection's life, its executions are recorded under
an owner id whose stored principal is another one.

## Expected fix

In `seed`, when a stored row's principal differs from a sighting that is not
yet recorded, treat it as `decide` would: mark that principal refused, so the
connection is refused at its next request, and count the clash where status
shows it. Or, if a sighting before the store is meant to be exempt, say why in
the observation-store spec ("When the endpoint appears").

Test first: a `Hello` as principal B before the store is installed, then a
stored row naming principal A under the same id: after seeding, B's next
request is refused (mutant: the refusal in `seed` removed).
