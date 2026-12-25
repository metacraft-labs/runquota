# A peer that keeps reconnecting can hold every VM-link slot

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `agents` @ `cf917659`, by reading, 2026-12-25 |
| Area | the daemon's virtual-machine link listener (`libs/runquota_daemon`, `runquotad --vm-link-vsock-port`) |
| Expectation | one peer that connects and never attaches cannot keep other guests from linking |
| Kind | robustness |
| Severity | low: the listener is off by default; a guest that cannot link is charged its whole shape, so the host admits less than it could, but no lease is over-granted |
| Source | review of the VM link's handshake deadline |

## Observed

The listener keeps at most `MaxVmLinks` (256) links
(`runquota_daemon.nim` ~12870). A link that has not attached with
`MachineLink` is closed when `VmLinkHandshakeMillis` (5 s) runs out (~13043).
The accept (~13060-13070) refuses a new connection only when 256 links are
open; it does not look at the peer's CID and keeps no count per CID.

So a peer that opens connections and opens new ones as fast as the old ones
time out, from one CID or from several, can keep all 256 slots taken by links
that never attach. Every further link, a real guest's included, is then
refused and counted in `links_refused`. A guest without a link is charged its
full shape, as when the listener is not running.

The listener runs only when `runquotad --vm-link-vsock-port` names a port
(~15069); the default is off.

## Expected fix

Bound the links that have not attached yet, not only all links: count them per
CID and refuse a new one from a CID that already holds a few (2 to 4), and keep
part of the 256 slots for attached links only, so that links still in their
handshake never take more than a share.

Test first: one CID that opens links in a loop and never attaches must not stop
a second CID from linking (mutant: the per-CID count removed).
