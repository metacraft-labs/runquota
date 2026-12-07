# A shared-CPU-group grant and reclaimed grants in a narrow tail fail at the `agents` baseline on a loaded host

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `agents` @ `aa83259`, and identically at `rqe-m22-p1` @ `f4fffa1` (which does not touch admission), built and run in its dev shell on a Linux CI host (x86_64, about 78% CPU busy, load average 17-18), 2026-12-07 |
| Area | admission across a CPU share group; reclaimed (predictive) admission |
| Expectation | the tests' own statements: a request larger than what a share group has left is queued until a lease of the group finishes; reclaimed grants start in a running job's narrow tail |
| Kind | defect (not yet attributed: admission, or the tests' sensitivity to a loaded host) |
| Severity | medium: two admission properties go unchecked on such a host |
| Source | attributing the failures of a full suite run of the identity-chain work |

## Observed

`RUNQUOTA_TEST_FILTER=<name> bash scripts/run_tests.sh`, one test at a time,
under the user's primary group (not under `sg`), in the dev shell, at both
commits:

- `t_e2e_runquota_multi_client_fairness`, "real daemon models host and VM
  shared CPU topology": machines `host` and `vm` share the CPU group
  `physical=4000`. With a 1000-milli lease running on each, a 2500-milli
  request on `host` should be queued (2000 left); it is not
  (`t_e2e_runquota_multi_client_fairness.nim:634`, `blockedDecision.queued`
  is false), and the later wait for its grant fails with "grant did not
  arrive for candidate 1002".
- `t_predictive_admission`, "several reclaimed grants together never exceed
  the predicted free CPU": no job starts in the first job's narrow tail where
  two should (`:690`, `inTail` 0, expected 2), and none after it ends where
  one should (`:691`, `afterEnd` 0, expected 1).

The other failing checks in `t_predictive_admission` in the same runs are the
child's nice value off by the runner's own nice (10 here), already recorded in
[the 2026-12-01 record](2026-12-01-twelve-tests-fail-at-the-agents-baseline-in-an-agent-session-on-a-host-with-a-system-daemon.md);
they are not this record.

## Not yet known

Whether either failure is admission or the host. The fairness daemon is
started with its CPU pressure pinned, so the host's load should not reach the
share-group decision; the reclaimed case depends on measured timing and may
not. Running both on an idle host at `aa83259` separates the two.
