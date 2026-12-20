# A nix-daemon budget test sees the interactive lease group only when the whole suite runs under an outer RunQuota lease

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `agents` @ `1eed18f3` and the merge `557f5c36` on top of it, on an x86_64 Linux workstation, 2026-12-20 |
| Area | `tests/integration/t_nix_daemon_builds_within_budget.nim`, `remote_and_local_builds_together` |
| Expectation | A test that asserts on lease groups gives the same answer whether or not the suite itself runs under a RunQuota lease. |
| Kind | defect (test infrastructure) |
| Severity | low: the test passes when run alone; the failure blocks a full-suite run started through `heavy-slot` |
| Source | a lander's merged-tree test run |

## Observed

`just test` was run on the merged tree through `heavy-slot`, which admits the run through `runquota run`,
so the whole suite ran inside one outer RunQuota lease. In that run
`remote_and_local_builds_together` failed four times at line 700:

```
Check failed: lease.group == "nixs-m"
lease.group was interactive
```

Run on its own, also through `heavy-slot`, the same test passed both at `1eed18f3` (the base) and at
`557f5c36` (the merge): `[OK] remote_and_local_builds_together`, no `interactive` lease. The same test also
passed in an earlier full-suite run of the merged change made without an outer RunQuota lease.

So the failure needs both the outer lease and the rest of the suite running beside the test. The leases the
test's nix daemon takes for its local and remote builds appear to land in the `interactive` group then.

Logs (sha256):

- full suite under the outer lease: `cecf72e93faef0a4b8c5f06af51570d4dc7cd6a28617c748a4d5832d60cd5e26`
- the test alone at `1eed18f3`: `aff1f3438db227e008b6177ce4b70328961a29eb53a12d68f00d5ffc1ca68d6d`
- the test alone at `557f5c36`: `94554dd9a4e16a79fffe7d259c697a8f5ba9d0b6afead35cc492c6ace68bb88f`

## Expected

The test pins the lease group it expects (or the environment the group is chosen from), so an outer RunQuota
lease around the suite cannot change it.

## Next step

Find what selects the `interactive` group for the test daemon's leases when the suite runs under an outer
lease (an inherited `RUNQUOTA_*` variable or the session the outer lease registers), and make the test set
that input itself.
