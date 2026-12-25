# An owner-id clash seen before the store is installed is accepted without a refusal

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `agents` @ `cf917659`, by reading, 2026-12-25 |
| Area | the daemon's owner ledger (`libs/runquota_daemon/src/runquota_daemon/owners.nim`) |
| Expectation | `docs/database.md` ("When the endpoint appears"): a clash with an owner recorded by an earlier daemon "is refused from the moment the store is installed" |
| Kind | robustness |
| Severity | low: only for a connection opened in the start-up window before the store is installed; that connection then keeps the wrong owner for its whole life |
| Source | review of the owner ledger |

## Observed

While the observation store is still being installed at start-up, a client's
`Hello` is kept in the owner ledger as a sighting that is not yet recorded.
When the store comes in, `seed` (`owners.nim` ~161-183) loads the stored
owners. A stored row that names a different principal under the same owner id
replaces the sighting, on purpose: the stored principal is the one every later
`Hello` is judged against. But the connection that made the earlier `Hello` is
not refused, and nothing records that the two disagreed.

The same disagreement found at a `Hello` after the store is in place is
refused and counted in `collisionsRefused` (~223-228: "owner id N is already
held by ...; refusing ... rather than let two accounts share one scope").
`docs/database.md` (~442-445) promises that refusal from the moment the store
is installed; the connection already open then is not refused. Seeding runs at every start with capture on
(`runquota_daemon.nim` ~1113), and capture is on by default.

So, for the rest of that connection's life, its executions are recorded under
an owner id whose stored principal is another one.

## Expected fix

In `seed`, when a stored row's principal differs from a sighting that is not
yet recorded, mark that principal refused, as the path after a failed owner
table read already does (~200-205), so the connection is refused at its next
request, and count the clash in `collisionsRefused`.

Test first: a `Hello` as principal B before the store is installed, then a
stored row naming principal A under the same id: after seeding, B's next
request is refused (mutant: the refusal in `seed` removed).
